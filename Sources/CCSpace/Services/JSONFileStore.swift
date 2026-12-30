import Foundation
import os

private let jsonFileStoreLog = Logger(
    subsystem: "com.ccspace.app",
    category: "JSONFileStore"
)

struct JSONFileStoreDocument {
    let fileName: String
    let data: Data
}

/// 包装一层"允许失败"的解码:单条记录损坏时该条为 nil,不中断整个数组的解码。
private struct FailableDecodable<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = try? container.decode(Value.self)
    }
}

struct JSONFileStore: Sendable {
    private static let stagingDirectoryPrefix = ".ccspace-json-write-"
    /// 多文档事务的"意图清单"前缀:rename 开始前落盘,提交完成后删除;
    /// 启动清理据此把崩溃中断的多文件提交回滚(全旧)或前滚(全新)。
    static let transactionManifestPrefix = ".ccspace-json-txn-"
    /// 陈旧回滚判定阈值:目标 mtime 比清单 mtime 晚出该值以上,判为"崩溃之后被合法重写",回滚防线跳过换回。
    /// 崩溃那次提交的 rename 距清单写入是毫秒~秒级,而崩溃后的合法重写至少以分钟计——120s 足以分开两类。
    static let staleRestoreMarginSeconds: TimeInterval = 120
    /// 回滚失败备份移出暂存目录后使用的前缀。必须与 `stagingDirectoryPrefix` 不同,否则下次启动的
    /// `cleanupStaleStagingDirectories` 会按 mtime 阈值把装着唯一备份的目录直接删掉。
    private static let rollbackBackupDirectoryPrefix = ".ccspace-json-rollback-backup-"

    private struct PendingTransactionManifest: Codable {
        let stagingDirectoryName: String
        let fileNames: [String]
    }
    /// 回滚备份保留最近 N 份:更旧的已不是"唯一可手工取回的副本",必须让启动清理回收——否则回滚
    /// 反复失败时无限累积(降级模式下其中含带明文 API Key 的 settings.json 副本)。
    private static let rollbackBackupDirectoryRetentionCount = 3
    /// 修剪的年龄下限:仅"超出保留份数 **且** mtime 超本龄期"的备份才可删。只用暂存目录的 10 分钟阈值时,
    /// 崩溃循环(连续快速重启)会剪掉用户尚未取回的最新明文 key 备份;24h 下限保证最新 1 份必不被剪。
    private static let rollbackBackupDirectoryMaxAge: TimeInterval = 24 * 3600

    let rootDirectory: URL

    init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
    }

    /// 清理崩溃/强退遗留的暂存目录,并收敛被崩溃打断的多文档事务;只处理"足够老"的对象以避开在途写入。
    /// **必须由 App 启动显式调用一次,不要放进 init**:本类型运行期被反复构造,放 init 会删掉正在进行的写入。
    static func cleanupStaleStagingDirectories(
        in rootDirectory: URL,
        olderThan interval: TimeInterval = 600,
        fileManager: FileManager = .default
    ) {
        let cutoff = Date().addingTimeInterval(-interval)
        // 事务清单必须先于暂存目录清理处理:未完成事务的暂存目录里装着回滚所需的
        // backup/,一旦被当作普通残留删掉,旧值就再也还不回去了。
        // 返回"本次未能自动恢复、必须保留待下次启动重试"的暂存目录名,后面的普通残留清理要跳过它们。
        let unrecoverableStagingDirectories = recoverInterruptedTransactions(
            in: rootDirectory,
            fileManager: fileManager,
            cutoff: cutoff
        )

        guard let entries = try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return
        }
        for url in entries where url.lastPathComponent.hasPrefix(stagingDirectoryPrefix) {
            guard unrecoverableStagingDirectories.contains(url.lastPathComponent) == false else {
                continue // 恢复失败的暂存目录还要留到下次启动重试,不能当普通残留清掉
            }
            let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? .distantPast
            guard modifiedAt < cutoff else { continue }
            // 暂存目录里可能装着 backup/(旧版数据副本):先把备份逃到 `.ccspace-json-rollback-backup-` 前缀下
            // (不受本清理管辖)再删暂存目录,否则会把"被覆写前的唯一副本"连同残留一起销毁。
            let backupDirectory = url.appendingPathComponent("backup", isDirectory: true)
            if let backups = try? fileManager.contentsOfDirectory(
                at: backupDirectory,
                includingPropertiesForKeys: nil
            ), backups.isEmpty == false {
                let recoveryDirectory = rootDirectory.appendingPathComponent(
                    "\(rollbackBackupDirectoryPrefix)\(UUID().uuidString)",
                    isDirectory: true
                )
                do {
                    try fileManager.moveItem(at: backupDirectory, to: recoveryDirectory)
                } catch {
                    // 备份挪不动(多为权限/磁盘异常)时绝不能删暂存目录——那恰好在"唯一副本"最需要保全时
                    // 把它销毁。保留整个暂存目录,下次启动重试。
                    jsonFileStoreLog.error("event=staging_backup_rescue_failed staging=\(url.lastPathComponent, privacy: .public) reason=\(error.localizedDescription, privacy: .public)")
                    continue
                }
            }
            try? fileManager.removeItem(at: url)
        }
        let rollbackBackups = entries
            .filter { $0.lastPathComponent.hasPrefix(rollbackBackupDirectoryPrefix) }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                return lhsDate > rhsDate
            }
        let backupAgeCutoff = Date().addingTimeInterval(-Self.rollbackBackupDirectoryMaxAge)
        for stale in rollbackBackups.dropFirst(rollbackBackupDirectoryRetentionCount) {
            let modifiedAt = (try? stale.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? .distantPast
            guard modifiedAt < backupAgeCutoff else { continue }
            try? fileManager.removeItem(at: stale)
        }
    }

    /// 按意图清单收敛被崩溃打断的多文档事务:仍有暂存文件未改名 ⇒ 回滚(已改名的用 backup/ 换回、无备份的
    /// 新建文档删掉);全部消失 ⇒ 提交已完成 ⇒ 只清残留。共用年龄阈值以避开并发实例的在途写入。
    private static func recoverInterruptedTransactions(
        in rootDirectory: URL,
        fileManager: FileManager,
        cutoff: Date
    ) -> Set<String> {
        var unrecoverableStagingNames: Set<String> = []
        guard let entries = try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return unrecoverableStagingNames
        }
        for url in entries where url.lastPathComponent.hasPrefix(transactionManifestPrefix) {
            let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? .distantPast
            guard modifiedAt < cutoff else { continue }
            guard let data = try? Data(contentsOf: url),
                  let manifest = try? JSONDecoder().decode(PendingTransactionManifest.self, from: data) else {
                try? fileManager.removeItem(at: url)
                continue
            }
            let stagingDirectory = rootDirectory.appendingPathComponent(
                manifest.stagingDirectoryName,
                isDirectory: true
            )
            guard fileManager.fileExists(atPath: stagingDirectory.path) else {
                // 暂存目录已不在(提交成功后只剩清单没删掉,或已被普通残留清理回收)——都无从回滚,清掉清单。
                try? fileManager.removeItem(at: url)
                continue
            }
            let stagedRemaining = manifest.fileNames.filter {
                fileManager.fileExists(atPath: stagingDirectory.appendingPathComponent($0).path)
            }
            if stagedRemaining.isEmpty {
                try? fileManager.removeItem(at: stagingDirectory)
                try? fileManager.removeItem(at: url)
                continue
            }
            var restoreFailed = false
            for fileName in manifest.fileNames {
                guard fileManager.fileExists(atPath: stagingDirectory.appendingPathComponent(fileName).path) == false else {
                    continue // 该文档未被提交,目标仍是旧值,不动
                }
                // 陈旧回滚防线:cutoff 只推迟处理不消灭它,若无条件换回会把"崩溃之后"的合法写入整体吞掉。
                // rename 保留暂存文件 mtime(≈清单写入时刻),目标 mtime 显著更晚只可能是崩溃后被合法重写。
                let destinationURL = rootDirectory.appendingPathComponent(fileName)
                let destinationModified = (try? destinationURL.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let rewrittenAfterCrash = destinationModified > modifiedAt.addingTimeInterval(Self.staleRestoreMarginSeconds)
                if rewrittenAfterCrash {
                    jsonFileStoreLog.warning(
                        "event=interrupted_transaction_stale_skip file=\(fileName, privacy: .public)"
                    )
                    continue
                }
                let backupURL = stagingDirectory
                    .appendingPathComponent("backup", isDirectory: true)
                    .appendingPathComponent(fileName)
                if fileManager.fileExists(atPath: backupURL.path) {
                    do {
                        try atomicReplace(stagedURL: backupURL, destinationURL: destinationURL)
                    } catch {
                        jsonFileStoreLog.error("event=interrupted_transaction_restore_failed file=\(fileName, privacy: .public) reason=\(error.localizedDescription, privacy: .public)")
                        restoreFailed = true
                    }
                } else if fileManager.fileExists(atPath: destinationURL.path) {
                    // 暂存文件已不在且无备份:该文件是本事务新建后搬入的,撤销即删除。
                    try? fileManager.removeItem(at: destinationURL)
                }
            }
            guard restoreFailed == false else {
                unrecoverableStagingNames.insert(manifest.stagingDirectoryName)
                continue // 保留清单与暂存目录,下次启动重试(普通残留清理会跳过它)
            }
            try? fileManager.removeItem(at: stagingDirectory)
            try? fileManager.removeItem(at: url)
        }
        return unrecoverableStagingNames
    }

    /// rename 只保证目录项原子性,不保证内容先落盘:系统崩溃/断电后目标可能已就位却是空/零页。
    /// 刻意不用 F_FULLFSYNC——写盘在调用线程(多为主线程)同步执行,全盘刷写可达秒级,fsync 已够覆盖崩溃窗口。
    static func fsyncFile(atPath path: String) throws {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// 把**目录项**变更(rename/link/unlink)同步到稳定存储:rename 本身可能滞留在目录元数据缓存里,
    /// 断电后目录回到改名前形态,提交完成的收敛才失去磁盘依据。O_RDONLY(非 FREAD)才能对目录生效。
    /// 与 `fsyncFile` 同口径刻意不用 `F_FULLFSYNC`:写盘在调用线程(多为主线程)同步执行,
    /// 全盘刷写可达秒级,普通 fsync 已覆盖崩溃窗口(此前目录这一处漏用 F_FULLFSYNC,是主线程卡顿源)。
    static func fsyncDirectory(atPath path: String) throws {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// 同卷 `rename(2)` 原子覆盖:目标在任一时刻都是完整旧内容或完整新内容,不存在 remove+move 的崩溃窗口。
    /// 不用 `FileManager.moveItem`(目标已存在报错)与 `replaceItemAt`(废纸篓会滞留含 API Key 的 settings.json)。
    static func atomicReplace(stagedURL: URL, destinationURL: URL) throws {
        let result: Int32 = stagedURL.withUnsafeFileSystemRepresentation { srcPtr in
            destinationURL.withUnsafeFileSystemRepresentation { dstPtr in
                guard let srcPtr, let dstPtr else {
                    errno = EINVAL
                    return Int32(-1)
                }
                return rename(srcPtr, dstPtr)
            }
        }
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// 把无法解码的数据文件保全为 `xxx.json.corrupt-<时间戳>` 副本,避免 Store 用空数据覆写后原内容不可恢复。
    /// 优先改名(move,不留旧文件);失败时退回复制(copy)。
    func preserveCorruptFile(named fileName: String) {
        let sourceURL = rootDirectory.appendingPathComponent(fileName)
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: sourceURL.path) else { return }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        // 固定 POSIX locale:用户区域为非公历或区域设置变化时,格式化结果可能含非数字
        // 字符,损坏副本文件名会不稳定甚至无法按时间排序。
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // 时间戳后追加短 UUID:同一秒内两次损坏会产生同名目标,
        // move 与 copy 会双双失败,两份内容都保全不下来。
        let stamp = "\(formatter.string(from: Date()))-\((UUID().uuidString as NSString).substring(to: 8))"
        let destinationURL = rootDirectory.appendingPathComponent("\(fileName).corrupt-\(stamp)")

        do {
            try fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
            do {
                try fileManager.moveItem(at: sourceURL, to: destinationURL)
            } catch {
                try fileManager.copyItem(at: sourceURL, to: destinationURL)
            }
            // 副本内容等同原文件(settings.json 等含工作区路径等隐私配置),收紧为仅本人可读写。
            // 失败必须留痕:静默 `try?` 会让"敏感副本没收紧权限"这件事无迹可读。
            do {
                try fileManager.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: destinationURL.path
                )
            } catch {
                jsonFileStoreLog.warning(
                    "event=corrupt_copy_chmod_failed file=\(destinationURL.lastPathComponent, privacy: .public) reason=\(error.localizedDescription, privacy: .public)"
                )
            }
        } catch {
            // 两种保全方式均失败:原文件保持原样、下次保存仍可能覆写;此处不能 throw
            // (调用方在启动错误路径上),只能留痕。
            jsonFileStoreLog.error("event=preserve_corrupt_file_failed file=\(fileName, privacy: .public) reason=\(error.localizedDescription, privacy: .public)")
        }
        pruneCorruptCopies(named: fileName)
    }

    /// 损坏副本可能含明文 API Key 等隐私数据,只保留最近若干份,避免永久累积。
    private func pruneCorruptCopies(named fileName: String, keepingMostRecent limit: Int = 5) {
        let fileManager = FileManager.default
        let prefix = "\(fileName).corrupt-"
        guard let entries = try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return
        }
        let copies = entries
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                return lhsDate > rhsDate
            }
        for stale in copies.dropFirst(limit) {
            try? fileManager.removeItem(at: stale)
        }
    }

    private func makeEncoder() -> JSONEncoder {
        Self.makeEncoder()
    }

    private func makeDecoder() -> JSONDecoder {
        Self.makeDecoder()
    }

    func save<T: Encodable>(_ value: T, as fileName: String) throws {
        try save([document(for: value, as: fileName)])
    }

    func document<T: Encodable>(for value: T, as fileName: String) throws -> JSONFileStoreDocument {
        JSONFileStoreDocument(
            fileName: fileName,
            data: try makeEncoder().encode(value)
        )
    }

    func save(_ documents: [JSONFileStoreDocument]) throws {
        guard documents.isEmpty == false else { return }

        try FileManager.default.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let stagingDirectory = rootDirectory
            .appendingPathComponent("\(Self.stagingDirectoryPrefix)\(UUID().uuidString)", isDirectory: true)
        let backupDirectory = stagingDirectory.appendingPathComponent("backup", isDirectory: true)
        // 暂存/备份目录一并按 0700 创建:数据文件含隐私配置,写入后到 chmod 0600 之间存在窗口
        // (以及崩溃残留待清理期间),目录 0700 保证同机其他用户无法遍历进入读取。
        try FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
            at: backupDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        // 回滚是否未能全部完成。为 true 时必须保留暂存目录——里面装着唯一一份备份。
        var rollbackFailed = false
        var manifestURL: URL?
        do {
            for document in documents {
                let stagedURL = stagingDirectory.appendingPathComponent(document.fileName)
                try document.data.write(to: stagedURL, options: .atomic)
                // 数据文件(settings.json 等)含工作区路径等隐私配置,收紧为仅当前用户可读写;
                // 后续 rename 是把该 inode 直接换到目标位置,权限随文件带过去。
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: stagedURL.path
                )
                try Self.fsyncFile(atPath: stagedURL.path)
            }
            if documents.count > 1 {
                // 多文档的"原子提交"对进程崩溃并不成立:逐个 rename 之间崩溃会留下部分新部分旧的混合态
                // (如"设置指新根、记录指旧根")。rename 开始前先落意图清单,启动据此回滚到全旧态。
                manifestURL = try writeTransactionManifest(
                    stagingDirectory: stagingDirectory,
                    documents: documents
                )
            }
            var newlyCreatedURLs: [URL] = []
            do {
                for document in documents {
                    let stagedURL = stagingDirectory.appendingPathComponent(document.fileName)
                    let destinationURL = rootDirectory.appendingPathComponent(document.fileName)
                    if FileManager.default.fileExists(atPath: destinationURL.path) {
                        let backupURL = backupDirectory.appendingPathComponent(document.fileName)
                        // 先复制到 `.tmp` 再改名:copyItem 在磁盘满等情况下失败时可能留下半截文件,
                        // 若直接写成正式备份名,回滚会把截断内容换回正式文件(最需要保数据的时刻丢数据)。
                        let backupTempURL = backupDirectory.appendingPathComponent(document.fileName + ".tmp")
                        try FileManager.default.copyItem(at: destinationURL, to: backupTempURL)
                        // 备份是跨启动恢复(recoverInterruptedTransactions)换回旧内容的来源:
                        // copyItem 不 fsync,断电后暂存里的备份可能是零页,回滚即把损坏写回正式文件。
                        try Self.fsyncFile(atPath: backupTempURL.path)
                        try FileManager.default.moveItem(at: backupTempURL, to: backupURL)
                        try Self.atomicReplace(stagedURL: stagedURL, destinationURL: destinationURL)
                    } else {
                        try FileManager.default.moveItem(at: stagedURL, to: destinationURL)
                        newlyCreatedURLs.append(destinationURL)
                    }
                }
            } catch {
                for url in newlyCreatedURLs.reversed() {
                    try? FileManager.default.removeItem(at: url)
                }
                // 回滚覆盖"凡备份存在者",而非仅成功完成的文档:任一 rename 成功即该文件已是新内容,
                // 但整批必须视为失败;未轮到的文档没有备份,fileExists 守卫自然跳过。
                for document in documents.reversed() {
                    let backupURL = backupDirectory.appendingPathComponent(document.fileName)
                    let destinationURL = rootDirectory.appendingPathComponent(document.fileName)
                    guard FileManager.default.fileExists(atPath: backupURL.path) else { continue }
                    do {
                        // rename(2) 原子换回旧内容,不经废纸篓;不能整体 try?:换回失败必须进 rollbackFailed 保住备份。
                        try Self.atomicReplace(stagedURL: backupURL, destinationURL: destinationURL)
                        // 换回的旧内容同样要落稳:否则断电后正式文件回到零页备份的形态。
                        try? Self.fsyncFile(atPath: destinationURL.path)
                    } catch let rollbackError {
                        jsonFileStoreLog.error("event=rollback_restore_failed file=\(document.fileName, privacy: .public) reason=\(rollbackError.localizedDescription, privacy: .public)")
                        rollbackFailed = true
                    }
                }
                throw error
            }
        } catch {
            // 本进程内的事务已中止(回滚已执行或无需执行),清单作废;
            // 删除失败留到下次启动,恢复逻辑会按"暂存目录已不在/已前滚"安全收敛。
            if let manifestURL {
                try? FileManager.default.removeItem(at: manifestURL)
            }
            if rollbackFailed {
                var recoveryPath = stagingDirectory.path
                let recoveryDirectory = rootDirectory.appendingPathComponent(
                    "\(Self.rollbackBackupDirectoryPrefix)\(UUID().uuidString)",
                    isDirectory: true
                )
                if (try? FileManager.default.moveItem(
                    at: backupDirectory,
                    to: recoveryDirectory
                )) != nil {
                    recoveryPath = recoveryDirectory.path
                    try? FileManager.default.removeItem(at: stagingDirectory)
                } else if (try? FileManager.default.moveItem(
                    at: stagingDirectory,
                    to: recoveryDirectory
                )) != nil {
                    recoveryPath = recoveryDirectory.path
                } else {
                    jsonFileStoreLog.error(
                        "event=backup_recovery_move_failed reason=both_attempts_failed path=\(stagingDirectory.path, privacy: .private)"
                    )
                }
                jsonFileStoreLog.error("event=save_rollback_incomplete backup_preserved path=\(recoveryPath, privacy: .private)")
                throw error
            }
            try? FileManager.default.removeItem(at: stagingDirectory)
            throw error
        }

        // 提交完成:先让 rename 的目录项落稳,再撤清单、清暂存。顺序不能反:若 fsync 排在清残留之后,
        // 断电会让"清单已删、rename 未落盘",依赖清单的跨启动恢复已无从回滚。
        try? Self.fsyncDirectory(atPath: rootDirectory.path)
        if let manifestURL {
            try? FileManager.default.removeItem(at: manifestURL)
        }
        try? FileManager.default.removeItem(at: stagingDirectory)
    }

    private func writeTransactionManifest(
        stagingDirectory: URL,
        documents: [JSONFileStoreDocument]
    ) throws -> URL {
        let manifest = PendingTransactionManifest(
            stagingDirectoryName: stagingDirectory.lastPathComponent,
            fileNames: documents.map(\.fileName)
        )
        let data = try makeEncoder().encode(manifest)
        let manifestURL = rootDirectory.appendingPathComponent(
            "\(Self.transactionManifestPrefix)\(UUID().uuidString).json"
        )
        try data.write(to: manifestURL, options: .atomic)
        try Self.fsyncFile(atPath: manifestURL.path)
        return manifestURL
    }

    /// 逐元素容错加载数组:整文件解码失败时丢弃坏记录、保留其余,而不是让整个文件被判为损坏清空
    /// (后者会级联触发下游启动对账把关联数据也清掉)。文件不存在或 JSON 结构不合法时返回 nil。
    func loadArrayToleratingBadElements<Value: Decodable>(
        _ type: Value.Type,
        from fileName: String
    ) -> (values: [Value], droppedCount: Int)? {
        let fileURL = rootDirectory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: fileURL),
              let elements = try? makeDecoder().decode([FailableDecodable<Value>].self, from: data) else {
            return nil
        }
        let values = elements.compactMap(\.value)
        return (values, elements.count - values.count)
    }

    func load<T: Decodable>(_ type: T.Type, from fileName: String) throws -> T {
        let fileURL = rootDirectory.appendingPathComponent(fileName)
        let data = try Data(contentsOf: fileURL)
        return try makeDecoder().decode(type, from: data)
    }

    func loadIfPresent<T: Decodable>(_ type: T.Type, from fileName: String, default defaultValue: @autoclosure () -> T) throws -> T {
        let fileURL = rootDirectory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return defaultValue()
        }
        return try load(type, from: fileName)
    }
}

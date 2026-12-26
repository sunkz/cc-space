import Foundation

struct RepositoryConfig: Equatable, Identifiable, Sendable, Codable {
    let id: UUID
    var gitURL: String
    var repoName: String
    /// 本地目录名;nil 表示沿用旧口径 repoName(旧数据零迁移)。
    var directoryName: String?
    var defaultBranch: String?
    var mrTargetBranches: [String]
    var createdAt: Date
    var updatedAt: Date

    var effectiveDirectoryName: String { directoryName ?? repoName }

    private enum CodingKeys: String, CodingKey {
        case id
        case gitURL
        case repoName
        case directoryName
        case defaultBranch
        case mrTargetBranches
        case createdAt
        case updatedAt
    }

    init(
        id: UUID,
        gitURL: String,
        repoName: String,
        directoryName: String? = nil,
        defaultBranch: String? = nil,
        mrTargetBranches: [String] = [],
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.gitURL = gitURL
        self.repoName = repoName
        self.directoryName = directoryName
        self.defaultBranch = defaultBranch
        self.mrTargetBranches = Self.deduplicated(mrTargetBranches)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        gitURL = try container.decode(String.self, forKey: .gitURL)
        repoName = try container.decode(String.self, forKey: .repoName)
        directoryName = try container.decodeIfPresent(String.self, forKey: .directoryName)
        defaultBranch = try container.decodeIfPresent(String.self, forKey: .defaultBranch)
        // 保序去重:手工编辑/导入的 JSON 可能含重复分支,直存会让 ForEach(id: \.self) 出现重复 ID(SwiftUI UB)。
        mrTargetBranches = Self.deduplicated(
            try container.decodeIfPresent([String].self, forKey: .mrTargetBranches) ?? []
        )
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(gitURL, forKey: .gitURL)
        try container.encode(repoName, forKey: .repoName)
        try container.encodeIfPresent(directoryName, forKey: .directoryName)
        try container.encodeIfPresent(defaultBranch, forKey: .defaultBranch)
        try container.encode(mrTargetBranches, forKey: .mrTargetBranches)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    /// 不变式收敛点:`mrTargetBranches` 无重复;解码路径与成员式构造(导入前的内存对象)都走这里。
    static func deduplicated(_ branches: [String]) -> [String] {
        var seen = Set<String>()
        return branches.filter { seen.insert($0).inserted }
    }
}

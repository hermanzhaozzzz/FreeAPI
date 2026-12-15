import Foundation

/// Only the newly entered key lives in the form. Resolve an existing key at the point of use.
struct MappingDraft: Equatable {
    let original: Backend?
    let id: UUID
    var name: String
    var transport: BackendTransport {
        didSet { if transport != oldValue { destinationChanged() } }
    }
    var address: String {
        didSet { if address != oldValue { destinationChanged() } }
    }
    var sshTarget: String {
        didSet { if sshTarget != oldValue { destinationChanged() } }
    }
    var localPort: String
    var key = "" {
        didSet { if !key.isEmpty { discardedKey = false } }
    }
    var removeKey = false
    private(set) var destinationEdited = false
    private(set) var discardedKey = false

    init(original: Backend?) {
        self.original = original
        id = original?.id ?? UUID()
        name = original?.name ?? ""
        transport = original?.transport ?? .ssh
        sshTarget = original?.sshTarget ?? ""
        localPort = original?.localPort.map(String.init) ?? ""
        address = original?.remoteURL ?? ""
    }

    private mutating func destinationChanged() {
        // Returning to a previous address must not resurrect a credential.
        destinationEdited = true
        removeKey = false
        if !key.isEmpty {
            key = ""
            discardedKey = true
        }
    }

    func candidate() throws -> Backend {
        guard let parsed = ServiceAddress.parse(address) else {
            throw BackendError.invalid("请填写含 http:// 或 https:// 的 API 地址，不含账号、参数或片段")
        }
        let ssh = transport == .ssh
        guard !ssh || parsed.scheme == "http" else {
            throw BackendError.invalid("SSH 隧道只支持 http:// 上游地址。访问 HTTPS 服务请选择直连。")
        }
        let port = Int(localPort)
        if ssh {
            guard localPort.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port, (1024...65535).contains(port) else {
                throw BackendError.invalid("请填写 1024–65535 之间的本地端口")
            }
        }
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Backend(
            id: id, name: displayName.isEmpty ? parsed.host : displayName,
            transport: transport, scheme: parsed.scheme, host: parsed.host, port: parsed.port, apiPath: parsed.path,
            localPort: ssh ? port : nil, sshTarget: ssh ? sshTarget : "", enabled: original?.enabled ?? true
        )
    }

    func resolvedKey(for candidate: Backend, stored: String) throws -> String {
        if removeKey { return "" }
        var value = key
        if value.isEmpty && !stored.isEmpty {
            // Moving the local listener alone does not change who receives the request.
            guard !destinationEdited, let prior = original, prior.id == candidate.id,
                  prior.hasSameDestination(as: candidate) else {
                throw BackendError.invalid("目标已改动。请重新输入 API Key，或勾选保存时移除原密钥。")
            }
            value = stored
        }
        guard value.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw BackendError.invalid("API Key 不能包含空白或控制字符")
        }
        return value
    }

    func requiresTest(for candidate: Backend, hasStoredKey: Bool) -> Bool {
        original?.hasSameConnection(as: candidate) != true || !key.isEmpty || removeKey
            || (destinationEdited && hasStoredKey)
    }
}

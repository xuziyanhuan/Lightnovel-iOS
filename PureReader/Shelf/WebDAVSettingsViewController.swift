#if canImport(UIKit)
import UIKit

/// Clean native settings screen for configuring self-hosted WebDAV sync
/// (Alist, Nextcloud, Synology/QNAP NAS, Caddy/Nginx WebDAV, Jianguoyun, etc.).
public final class WebDAVSettingsViewController: UITableViewController {
    public var onSyncCompleted: (() -> Void)?

    private let store = ReadingStore.shared
    private let syncManager = WebDAVSyncManager.shared

    private var config: WebDAVConfig
    private var password: String

    private let enableSwitch = UISwitch()
    private let serverURLField = UITextField()
    private let remoteDirField = UITextField()
    private let usernameField = UITextField()
    private let passwordField = UITextField()

    private let autoProgressSwitch = UISwitch()
    private let autoSettingsSwitch = UISwitch()
    private let autoUploadSwitch = UISwitch()

    private var isWorking = false
    private var statusMessage: String?

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    public init() {
        self.config = ReadingStore.shared.loadWebDAVConfig()
        self.password = ReadingStore.shared.loadWebDAVPassword()
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = "WebDAV 云同步"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "保存", style: .done, target: self, action: #selector(onSave))
        tableView.keyboardDismissMode = .onDrag

        setupFields()
    }

    private func setupFields() {
        enableSwitch.isOn = config.isEnabled
        enableSwitch.addTarget(self, action: #selector(onSwitchChanged), for: .valueChanged)

        configureTextField(serverURLField, placeholder: "https://your-nas.com/dav", text: config.serverURL, keyboard: .URL)
        configureTextField(remoteDirField, placeholder: "PureReader", text: config.remoteDirectory, keyboard: .default)
        configureTextField(usernameField, placeholder: "用户名", text: config.username, keyboard: .default)
        configureTextField(passwordField, placeholder: "密码 / 应用专用密码", text: password, keyboard: .default)
        passwordField.isSecureTextEntry = true

        autoProgressSwitch.isOn = config.autoSyncProgress
        autoProgressSwitch.addTarget(self, action: #selector(onSwitchChanged), for: .valueChanged)

        autoSettingsSwitch.isOn = config.autoSyncSettings
        autoSettingsSwitch.addTarget(self, action: #selector(onSwitchChanged), for: .valueChanged)

        autoUploadSwitch.isOn = config.autoUploadBooks
        autoUploadSwitch.addTarget(self, action: #selector(onSwitchChanged), for: .valueChanged)
    }

    private func configureTextField(_ tf: UITextField, placeholder: String, text: String, keyboard: UIKeyboardType) {
        tf.placeholder = placeholder
        tf.text = text
        tf.keyboardType = keyboard
        tf.autocapitalizationType = .none
        tf.autocorrectionType = .no
        tf.clearButtonMode = .whileEditing
        tf.textAlignment = .right
        tf.font = UIFont.systemFont(ofSize: 15)
        tf.returnKeyType = .done
        tf.addTarget(self, action: #selector(onFieldReturn), for: .editingDidEndOnExit)
    }

    private func collectFormIntoConfig() {
        config.isEnabled = enableSwitch.isOn
        config.serverURL = serverURLField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dir = remoteDirField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        config.remoteDirectory = dir.isEmpty ? "PureReader" : dir
        config.username = usernameField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        config.autoSyncProgress = autoProgressSwitch.isOn
        config.autoSyncSettings = autoSettingsSwitch.isOn
        config.autoUploadBooks = autoUploadSwitch.isOn
        password = passwordField.text ?? ""
    }

    private func persistConfig() {
        collectFormIntoConfig()
        store.saveWebDAVConfig(config)
        store.saveWebDAVPassword(password)
    }

    @objc private func onFieldReturn() {
        view.endEditing(true)
    }

    @objc private func onSwitchChanged() {
        persistConfig()
    }

    @objc private func onSave() {
        view.endEditing(true)
        persistConfig()
        syncManager.resetSessionFailureState()
        onSyncCompleted?()
        navigationController?.popViewController(animated: true)
    }

    // MARK: - Actions

    private func runTestConnection() {
        guard !isWorking else { return }
        view.endEditing(true)
        persistConfig()
        isWorking = true
        statusMessage = "正在连接并初始化云端目录…"
        tableView.reloadSections(IndexSet(integer: 2), with: .none)

        Task {
            do {
                try await syncManager.testConnection(config: config, password: password)
                await MainActor.run {
                    self.isWorking = false
                    self.statusMessage = "连接成功！已就绪云端目录 /\(self.config.normalizedRemoteDirectory)/"
                    if !self.enableSwitch.isOn {
                        self.enableSwitch.setOn(true, animated: true)
                        self.persistConfig()
                    }
                    self.tableView.reloadSections(IndexSet(integer: 2), with: .none)
                }
            } catch {
                await MainActor.run {
                    self.isWorking = false
                    self.statusMessage = "连接失败：\(error.localizedDescription)"
                    self.tableView.reloadSections(IndexSet(integer: 2), with: .none)
                }
            }
        }
    }

    private func runFullSyncNow() {
        guard !isWorking else { return }
        view.endEditing(true)
        if !enableSwitch.isOn {
            enableSwitch.setOn(true, animated: true)
        }
        persistConfig()
        isWorking = true
        statusMessage = "正在双向同步书籍、进度、书签与设置…"
        tableView.reloadSections(IndexSet(integer: 2), with: .none)

        Task {
            do {
                let summary = try await syncManager.performFullSync()
                await MainActor.run {
                    self.isWorking = false
                    self.config = self.store.loadWebDAVConfig()
                    self.statusMessage = "同步完成：上传 \(summary.uploadedBooks) 本书 · 发现云端 \(summary.discoveredCloudBooks) 本 · 同步 \(summary.syncedStates) 份进度"
                    self.tableView.reloadSections(IndexSet(integer: 2), with: .none)
                    self.onSyncCompleted?()
                }
            } catch {
                await MainActor.run {
                    self.isWorking = false
                    self.statusMessage = "同步失败：\(error.localizedDescription)"
                    self.tableView.reloadSections(IndexSet(integer: 2), with: .none)
                }
            }
        }
    }

    // MARK: - UITableViewDataSource & Delegate

    public override func numberOfSections(in tableView: UITableView) -> Int {
        3
    }

    public override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 5
        case 1: return 3
        case 2: return 2
        default: return 0
        }
    }

    public override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return "WebDAV 服务器配置"
        case 1: return "同步选项"
        case 2: return "连接与同步"
        default: return nil
        }
    }

    public override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0:
            return "支持自建 WebDAV / Alist / Nextcloud / 群晖 NAS / 坚果云等（密码仅保存在本地应用沙盒，卸载即自动清除）。"
        case 1:
            return "书籍按文件内容 SHA-256 指纹匹配，跨设备导入同一本书也能自动对齐阅读进度与书签。"
        case 2:
            if let msg = statusMessage { return msg }
            if let last = config.lastSyncDate {
                return "上次同步：\(Self.dateFormatter.string(from: last))"
            }
            return "云端目录结构：/\(config.normalizedRemoteDirectory)/books/（书籍）与 state/（进度与书签）"
        default:
            return nil
        }
    }

    public override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none

        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            cell.textLabel?.text = "启用 WebDAV 同步"
            cell.accessoryView = enableSwitch
        case (0, 1):
            embedFieldCell(cell, title: "服务器地址", field: serverURLField)
        case (0, 2):
            embedFieldCell(cell, title: "云端目录", field: remoteDirField)
        case (0, 3):
            embedFieldCell(cell, title: "用户名", field: usernameField)
        case (0, 4):
            embedFieldCell(cell, title: "密码", field: passwordField)

        case (1, 0):
            cell.textLabel?.text = "进/退阅读页自动同步进度与书签"
            cell.textLabel?.font = UIFont.systemFont(ofSize: 15)
            cell.accessoryView = autoProgressSwitch
        case (1, 1):
            cell.textLabel?.text = "同步阅读偏好设置"
            cell.textLabel?.font = UIFont.systemFont(ofSize: 15)
            cell.accessoryView = autoSettingsSwitch
        case (1, 2):
            cell.textLabel?.text = "导入新书时自动上传原文件"
            cell.textLabel?.font = UIFont.systemFont(ofSize: 15)
            cell.accessoryView = autoUploadSwitch

        case (2, 0):
            cell.selectionStyle = isWorking ? .none : .default
            cell.textLabel?.text = "测试连接并初始化目录"
            cell.textLabel?.textAlignment = .center
            cell.textLabel?.textColor = isWorking ? .secondaryLabel : .systemBlue
        case (2, 1):
            cell.selectionStyle = isWorking ? .none : .default
            cell.textLabel?.text = isWorking ? "正在同步…" : "立即双向同步"
            cell.textLabel?.textAlignment = .center
            cell.textLabel?.font = UIFont.systemFont(ofSize: 16, weight: .medium)
            cell.textLabel?.textColor = isWorking ? .secondaryLabel : UIColor(hex: "#ED424B")
        default:
            break
        }
        return cell
    }

    public override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 2 && indexPath.row == 0 {
            runTestConnection()
        } else if indexPath.section == 2 && indexPath.row == 1 {
            runFullSyncNow()
        }
    }

    private func embedFieldCell(_ cell: UITableViewCell, title: String, field: UITextField) {
        let label = UILabel()
        label.text = title
        label.font = UIFont.systemFont(ofSize: 15)
        label.translatesAutoresizingMaskIntoConstraints = false

        field.removeFromSuperview()
        field.translatesAutoresizingMaskIntoConstraints = false

        cell.contentView.addSubview(label)
        cell.contentView.addSubview(field)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 18),
            label.centerYAnchor.constraint(equalTo: cell.contentView.centerYAnchor),
            label.widthAnchor.constraint(equalToConstant: 86),

            field.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -16),
            field.centerYAnchor.constraint(equalTo: cell.contentView.centerYAnchor),
            field.heightAnchor.constraint(equalToConstant: 36)
        ])
    }
}
#endif

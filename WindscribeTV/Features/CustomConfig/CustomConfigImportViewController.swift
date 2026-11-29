//
//  CustomConfigImportViewController.swift
//  WindscribeTV
//
//  "Add Custom Config" screen for tvOS. tvOS has no document picker, so this
//  screen starts a temporary LAN web server (CustomConfigWebServer) and shows
//  the address to open on a phone/computer on the same network. The posted
//  WireGuard .conf is saved through the existing CustomConfigRepository,
//  exactly like the iOS document-picker import.
//

import UIKit

class CustomConfigImportViewController: UIViewController {
    // Injected by the presenting view controller.
    var customConfigRepository: CustomConfigRepository!

    /// Called on the main queue after a config was imported successfully.
    var onImportSuccess: (() -> Void)?

    private let server = CustomConfigWebServer(port: 18080)

    private let titleLabel = UILabel()
    private let instructionsLabel = UILabel()
    private let addressLabel = UILabel()
    private let statusLabel = UILabel()
    private let doneButton = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        startServer()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        server.stop()
    }

    // MARK: - UI

    private func setupUI() {
        view.backgroundColor = .black

        titleLabel.text = "Add Custom Config"
        titleLabel.font = UIFont.boldSystemFont(ofSize: 57)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center

        instructionsLabel.text = "On a phone or computer connected to the same network, open this address in a browser and paste your WireGuard .conf file:"
        instructionsLabel.font = UIFont.systemFont(ofSize: 31)
        instructionsLabel.textColor = .lightGray
        instructionsLabel.textAlignment = .center
        instructionsLabel.numberOfLines = 0

        addressLabel.font = UIFont.boldSystemFont(ofSize: 48)
        addressLabel.textColor = .white
        addressLabel.textAlignment = .center
        addressLabel.text = "Starting server..."

        statusLabel.font = UIFont.systemFont(ofSize: 29)
        statusLabel.textColor = .lightGray
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        statusLabel.text = "Waiting for a config..."

        doneButton.setTitle("Done", for: .normal)
        doneButton.titleLabel?.font = UIFont.systemFont(ofSize: 31)
        doneButton.addTarget(self, action: #selector(doneTapped), for: .primaryActionTriggered)

        let stack = UIStackView(arrangedSubviews: [titleLabel, instructionsLabel, addressLabel, statusLabel, doneButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 36
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 160),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -160)
        ])
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        return [doneButton]
    }

    @objc private func doneTapped() {
        dismiss(animated: true)
    }

    // MARK: - Server

    private func startServer() {
        server.onImport = { [weak self] name, configText, completion in
            guard let self = self else {
                completion(false, "The import screen was closed before the config could be saved.")
                return
            }
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmedName.isEmpty ? "CustomConfig" : trimmedName
            let fileName = displayName.hasSuffix(".conf") ? displayName : "\(displayName).conf"
            // Browsers submit textarea content with CRLF line endings; normalize
            // so the repository's line parser doesn't keep a trailing "\r"
            // (e.g. in the Endpoint port).
            let normalizedConfig = configText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let data = Data(normalizedConfig.utf8)
            Task {
                do {
                    try await self.customConfigRepository.saveWgConfig(data: data, fileName: fileName)
                    DispatchQueue.main.async {
                        self.statusLabel.text = "Imported '\(displayName)'. You can close this screen and select it from the Custom Config list."
                        self.onImportSuccess?()
                    }
                    completion(true, "'\(displayName)' was imported. You can now select it under Custom Config in the Windscribe TV server list.")
                } catch {
                    DispatchQueue.main.async {
                        self.statusLabel.text = "Import failed: that file is not a valid WireGuard config."
                    }
                    completion(false, "That file is not a valid WireGuard config. Check that it contains an [Interface] and a [Peer] section with an Endpoint line.")
                }
            }
        }

        do {
            try server.start()
            if let ip = LocalNetworkAddress.ipv4Address() {
                addressLabel.text = "http://\(ip):\(server.port)"
            } else {
                addressLabel.text = "http://<Apple TV IP>:\(server.port)"
                statusLabel.text = "Could not determine this Apple TV's IP address. Check Settings > Network on the Apple TV and use that address."
            }
        } catch {
            addressLabel.text = "Server failed to start"
            statusLabel.text = "Could not start the import server on port \(server.port). Please go back and try again."
        }
    }
}

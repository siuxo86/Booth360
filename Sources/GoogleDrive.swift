import Foundation
import Security

/// Archivio sicuro (Portachiavi) per i token di accesso
enum Keychain {
    private static let service = "com.booth360.app"

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }

    static func set(_ value: String, for key: String) {
        SecItemDelete(query(key) as CFDictionary)
        var add = query(key)
        add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func remove(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}

/// Caricamento dei video su Google Drive (accesso "dispositivo": codice da inserire su google.com/device)
enum GoogleDrive {
    struct DeviceCode {
        let deviceCode: String
        let userCode: String
        let verificationURL: String
        let interval: Int
        let expiresIn: Int
    }

    private static let tokenURL = "https://oauth2.googleapis.com/token"

    private static func form(_ params: [String: String]) -> Data {
        let s = params.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v)"
        }.joined(separator: "&")
        return Data(s.utf8)
    }

    private static func json(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private static func message(_ j: [String: Any]) -> String {
        if let e = j["error"] as? [String: Any], let m = e["message"] as? String { return m }
        if let d = j["error_description"] as? String { return d }
        if let e = j["error"] as? String { return e }
        return "risposta non valida"
    }

    private static func postForm(_ url: String, _ params: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = form(params)
        let (data, _) = try await URLSession.shared.data(for: req)
        return json(data)
    }

    // MARK: - Collegamento account

    static func requestDeviceCode(clientID: String) async throws -> DeviceCode {
        let j = try await postForm("https://oauth2.googleapis.com/device/code",
                                   ["client_id": clientID,
                                    "scope": "https://www.googleapis.com/auth/drive.file"])
        guard let dc = j["device_code"] as? String,
              let uc = j["user_code"] as? String,
              let vu = (j["verification_url"] as? String) ?? (j["verification_uri"] as? String) else {
            throw ProcessError.exportFailed(message(j))
        }
        return DeviceCode(deviceCode: dc, userCode: uc, verificationURL: vu,
                          interval: (j["interval"] as? Int) ?? 5,
                          expiresIn: (j["expires_in"] as? Int) ?? 1800)
    }

    static func waitForAuthorization(clientID: String, secret: String, code: DeviceCode) async throws {
        var interval = code.interval
        let deadline = Date().addingTimeInterval(Double(code.expiresIn))
        while Date() < deadline {
            try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            let j = try await postForm(tokenURL,
                                       ["client_id": clientID,
                                        "client_secret": secret,
                                        "device_code": code.deviceCode,
                                        "grant_type": "urn:ietf:params:oauth:grant-type:device_code"])
            if let at = j["access_token"] as? String {
                store(j, access: at)
                return
            }
            switch j["error"] as? String {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            default: throw ProcessError.exportFailed(message(j))
            }
        }
        throw ProcessError.exportFailed("codice scaduto, riprova")
    }

    private static func store(_ j: [String: Any], access: String) {
        Keychain.set(access, for: "gd.access")
        if let r = j["refresh_token"] as? String { Keychain.set(r, for: "gd.refresh") }
        let seconds = (j["expires_in"] as? Double) ?? 3600
        UserDefaults.standard.set(Date().addingTimeInterval(seconds - 60), forKey: "gd.expiry")
    }

    static var isLinked: Bool { Keychain.get("gd.refresh") != nil }

    static func unlink() {
        Keychain.remove("gd.access")
        Keychain.remove("gd.refresh")
        UserDefaults.standard.removeObject(forKey: "gd.expiry")
        for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasPrefix("gd.folder") {
            UserDefaults.standard.removeObject(forKey: k)
        }
    }

    private static func accessToken(clientID: String, secret: String) async throws -> String {
        if let at = Keychain.get("gd.access"),
           let exp = UserDefaults.standard.object(forKey: "gd.expiry") as? Date, exp > Date() {
            return at
        }
        guard let refresh = Keychain.get("gd.refresh") else {
            throw ProcessError.exportFailed("Google Drive non collegato")
        }
        let j = try await postForm(tokenURL,
                                   ["client_id": clientID, "client_secret": secret,
                                    "refresh_token": refresh, "grant_type": "refresh_token"])
        guard let at = j["access_token"] as? String else {
            throw ProcessError.exportFailed(message(j))
        }
        store(j, access: at)
        return at
    }

    // MARK: - Caricamento

    private static func jsonRequest(_ method: String, _ url: String, token: String,
                                    body: [String: Any]?) async throws -> ([String: Any], HTTPURLResponse) {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw ProcessError.exportFailed("nessuna risposta da Google") }
        return (json(data), http)
    }

    private static func folderKey(_ event: String) -> String { "gd.folder.\(event)" }

    private static func createFolder(token: String, event: String) async throws -> String {
        let name = event.isEmpty ? "Magic Party Booth" : "Magic Party Booth - \(event)"
        let (j, http) = try await jsonRequest("POST", "https://www.googleapis.com/drive/v3/files", token: token,
                                              body: ["name": name,
                                                     "mimeType": "application/vnd.google-apps.folder"])
        guard (200..<300).contains(http.statusCode), let id = j["id"] as? String else {
            throw ProcessError.exportFailed(message(j))
        }
        // cartella visibile a chiunque abbia il link (serve alla galleria web)
        _ = try await jsonRequest("POST", "https://www.googleapis.com/drive/v3/files/\(id)/permissions",
                                  token: token, body: ["role": "reader", "type": "anyone"])
        UserDefaults.standard.set(id, forKey: folderKey(event))
        return id
    }

    /// nil se la cartella non esiste più
    private static func uploadFile(_ file: URL, name: String, token: String, folder: String) async throws -> String? {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0
        var start = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable")!)
        start.httpMethod = "POST"
        start.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        start.setValue("video/mp4", forHTTPHeaderField: "X-Upload-Content-Type")
        start.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
        start.httpBody = try JSONSerialization.data(withJSONObject: ["name": name, "parents": [folder]])
        let (d1, r1) = try await URLSession.shared.data(for: start)
        guard let h1 = r1 as? HTTPURLResponse else { throw ProcessError.exportFailed("nessuna risposta da Google") }
        if h1.statusCode == 404 { return nil }
        guard h1.statusCode == 200, let loc = h1.value(forHTTPHeaderField: "Location"),
              let upURL = URL(string: loc) else {
            throw ProcessError.exportFailed(message(json(d1)))
        }

        var put = URLRequest(url: upURL)
        put.httpMethod = "PUT"
        put.timeoutInterval = 900
        put.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        let (d2, r2) = try await URLSession.shared.upload(for: put, fromFile: file)
        guard let h2 = r2 as? HTTPURLResponse, (200..<300).contains(h2.statusCode),
              let id = json(d2)["id"] as? String else {
            throw ProcessError.exportFailed(message(json(d2)))
        }
        return id
    }

    /// Apre una sessione di caricamento riprendibile: il file vero e proprio viene poi inviato in background dal sistema.
    static func startResumable(file: URL, clientID: String, secret: String,
                               event: String) async throws -> (url: URL, folder: String) {
        let token = try await accessToken(clientID: clientID, secret: secret)
        var folder = UserDefaults.standard.string(forKey: folderKey(event))
        if folder == nil { folder = try await createFolder(token: token, event: event) }
        for _ in 0..<2 {
            if let u = try await startSession(file, token: token, folder: folder!) { return (u, folder!) }
            folder = try await createFolder(token: token, event: event)   // cartella cancellata: la ricreo
        }
        throw ProcessError.exportFailed("impossibile avviare il caricamento")
    }

    private static func startSession(_ file: URL, token: String, folder: String) async throws -> URL? {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0
        var start = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable")!)
        start.httpMethod = "POST"
        start.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        start.setValue("video/mp4", forHTTPHeaderField: "X-Upload-Content-Type")
        start.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
        start.httpBody = try JSONSerialization.data(withJSONObject: ["name": file.lastPathComponent, "parents": [folder], "mimeType": "video/mp4"])
        let (d1, r1) = try await URLSession.shared.data(for: start)
        guard let h1 = r1 as? HTTPURLResponse else { throw ProcessError.exportFailed("nessuna risposta da Google") }
        if h1.statusCode == 404 { return nil }
        guard h1.statusCode == 200, let loc = h1.value(forHTTPHeaderField: "Location"),
              let upURL = URL(string: loc) else {
            throw ProcessError.exportFailed(message(json(d1)))
        }
        return upURL
    }

    /// Eventi già creati (nome, id cartella), per riaprirne il QR quando serve
    static func knownEvents() -> [(name: String, folder: String)] {
        let prefix = "gd.folder."
        return UserDefaults.standard.dictionaryRepresentation().compactMap { k, v in
            guard k.hasPrefix(prefix), let f = v as? String else { return nil }
            return (String(k.dropFirst(prefix.count)), f)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func cachedFolder(event: String) -> String? {
        UserDefaults.standard.string(forKey: folderKey(event))
    }

    /// Cartella dell'evento (la crea se non esiste ancora)
    static func eventFolder(clientID: String, secret: String, event: String) async throws -> String {
        let token = try await accessToken(clientID: clientID, secret: secret)
        if let f = cachedFolder(event: event) { return f }
        return try await createFolder(token: token, event: event)
    }

    struct Uploaded {
        let fileID: String
        let folderID: String
        var viewLink: String { "https://drive.google.com/file/d/\(fileID)/view" }
    }

    static func upload(file: URL, clientID: String, secret: String, event: String = "") async throws -> Uploaded {
        let token = try await accessToken(clientID: clientID, secret: secret)
        let name = file.lastPathComponent

        var folder = UserDefaults.standard.string(forKey: folderKey(event))
        if folder == nil { folder = try await createFolder(token: token, event: event) }
        var fileID = try await uploadFile(file, name: name, token: token, folder: folder!)
        if fileID == nil {
            folder = try await createFolder(token: token, event: event)
            fileID = try await uploadFile(file, name: name, token: token, folder: folder!)
        }
        guard let id = fileID else { throw ProcessError.exportFailed("caricamento non riuscito") }

        let (j, http) = try await jsonRequest("POST",
                                              "https://www.googleapis.com/drive/v3/files/\(id)/permissions",
                                              token: token, body: ["role": "reader", "type": "anyone"])
        guard (200..<300).contains(http.statusCode) else { throw ProcessError.exportFailed(message(j)) }
        return Uploaded(fileID: id, folderID: folder!)
    }
}

// MARK: - Controllo di salute (avvisa subito se qualcosa non va)

extension GoogleDrive {
    /// Dimentica la cartella di un evento: al prossimo video ne viene creata una nuova
    static func forgetFolder(event: String) {
        UserDefaults.standard.removeObject(forKey: folderKey(event))
    }

    /// Avviso una tantum quando la cartella dell'evento è stata ricreata
    static var healNotice: String?

    private static func offlineText() -> String {
        "Nessuna connessione a internet: Google Drive non è raggiungibile. I video restano nel telefono e partono da soli quando torna la rete."
    }

    /// Controlla tutta la catena: dati inseriti, collegamento, accesso, cartella dell'evento, spazio e pagina della galleria.
    /// Restituisce nil se è tutto a posto, altrimenti il problema in italiano semplice.
    static func healthCheck(clientID: String, secret: String, event: String) async -> String? {
        if clientID.isEmpty || secret.isEmpty {
            return "Mancano l'ID client o il segreto di Google. Apri Impostazioni → Google Drive e inseriscili."
        }
        guard isLinked else {
            return "Google Drive NON è collegato. Apri Impostazioni → Google Drive e premi «Collega Google Drive»."
        }
        let token: String
        do {
            token = try await accessToken(clientID: clientID, secret: secret)
        } catch is URLError {
            return offlineText()
        } catch {
            let m = error.localizedDescription.lowercased()
            if m.contains("expired") || m.contains("revoked") || m.contains("invalid_grant") {
                return "Il collegamento a Google Drive è scaduto. Apri Impostazioni → Google Drive e ricollegalo."
            }
            if m.contains("invalid_client") || m.contains("unauthorized") {
                return "L'ID client o il segreto di Google non sono validi. Controllali in Impostazioni → Google Drive."
            }
            return "Google Drive non risponde: \(error.localizedDescription)"
        }

        do {
            let (j, http) = try await jsonRequest("GET",
                "https://www.googleapis.com/drive/v3/files?pageSize=1&fields=files(id)", token: token, body: nil)
            if http.statusCode == 401 {
                return "Google rifiuta l'accesso. Apri Impostazioni → Google Drive e ricollegalo."
            }
            if !(200..<300).contains(http.statusCode) {
                let m = message(j)
                let low = m.lowercased()
                if low.contains("not been used") || low.contains("disabled") {
                    return "Google Drive API non è attiva nel progetto Google Cloud. Va attivata, poi riprova."
                }
                return "Google Drive risponde con un errore: \(m)"
            }

            if let f = cachedFolder(event: event) {
                let (fj, fh) = try await jsonRequest("GET",
                    "https://www.googleapis.com/drive/v3/files/\(f)?fields=id,trashed", token: token, body: nil)
                if fh.statusCode == 404 || (fj["trashed"] as? Bool) == true {
                    // cartella cancellata: ne creo subito una nuova e lo segnalo
                    UserDefaults.standard.removeObject(forKey: folderKey(event))
                    _ = try await createFolder(token: token, event: event)
                    healNotice = "La cartella dell'evento su Drive era stata cancellata: ne ho creata una nuova. Il QR è cambiato: se l'avevi già stampato, riaprilo da Impostazioni e ristampalo."
                    return nil
                }
                let (pj, ph) = try await jsonRequest("GET",
                    "https://www.googleapis.com/drive/v3/files/\(f)/permissions?fields=permissions(type,role)",
                    token: token, body: nil)
                if (200..<300).contains(ph.statusCode) {
                    var isPublic = false
                    for p in (pj["permissions"] as? [[String: Any]]) ?? [] where (p["type"] as? String) == "anyone" {
                        isPublic = true
                    }
                    if !isPublic {
                        return "La cartella dell'evento non è visibile con il link: gli ospiti non vedrebbero i video dal QR."
                    }
                }
            }

            let (qj, qh) = try await jsonRequest("GET",
                "https://www.googleapis.com/drive/v3/about?fields=storageQuota", token: token, body: nil)
            if (200..<300).contains(qh.statusCode), let q = qj["storageQuota"] as? [String: Any],
               let lim = Double((q["limit"] as? String) ?? ""), let use = Double((q["usage"] as? String) ?? ""),
               lim > 0, lim - use < 1_000_000_000 {
                return "Lo spazio su Google Drive è quasi finito (meno di 1 GB liberi). I video potrebbero non essere caricati."
            }
        } catch is URLError {
            return offlineText()
        } catch {
            return "Google Drive non risponde: \(error.localizedDescription)"
        }

        var galleryReq = URLRequest(url: URL(string: Gallery.base)!)
        galleryReq.timeoutInterval = 10
        galleryReq.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (_, resp) = try await URLSession.shared.data(for: galleryReq)
            if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
                return "La pagina della galleria per gli ospiti non risponde (errore \(h.statusCode)): il QR non funzionerebbe."
            }
        } catch {
            return "La pagina della galleria per gli ospiti non si apre: il QR potrebbe non funzionare."
        }
        return nil
    }
}

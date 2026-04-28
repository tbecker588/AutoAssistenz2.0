//
//  ContentView.swift
//  Auto Assistenz 2.0
//
//  Created by Thomas Becker on 09.04.26.
//

import AVFoundation
import CoreImage
import PDFKit
import PhotosUI
import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Vision
import VisionKit

enum SupabaseProjektKonfiguration {
    static var urlString: String {
        Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String ?? ""
    }

    static var anonKey: String {
        Bundle.main.object(forInfoDictionaryKey: "SUPABASE_ANON_KEY") as? String ?? ""
    }

    static var istGueltig: Bool {
        let hatURL = !urlString.isEmpty && !urlString.contains("DEIN-PROJEKT")
        let hatKey = !anonKey.isEmpty && !anonKey.contains("DEIN-ANON-KEY")
        return hatURL && hatKey
    }
}

private struct SupabaseLoginAntwort: Decodable {
    let access_token: String
    let refresh_token: String
    let token_type: String
    let expires_in: Int?
    let user: SupabaseLoginUser?
}

private struct SupabaseLoginUser: Decodable {
    let email: String?
}

private struct SupabaseFehlerAntwort: Decodable {
    let msg: String?
    let message: String?
    let error_description: String?
}

private struct SupabaseSitzung: Codable {
    let accessToken: String
    let refreshToken: String
    let tokenType: String
    let expiresAt: Date?
    let email: String
}

private enum SupabaseSitzungsspeicher {
    private static let key = "supabase.sitzung.v1"

    static func speichern(loginAntwort: SupabaseLoginAntwort, email: String) {
        let expiresAt: Date?
        if let expiresIn = loginAntwort.expires_in {
            expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
        } else {
            expiresAt = nil
        }

        let sitzung = SupabaseSitzung(
            accessToken: loginAntwort.access_token,
            refreshToken: loginAntwort.refresh_token,
            tokenType: loginAntwort.token_type,
            expiresAt: expiresAt,
            email: email
        )

        if let data = try? JSONEncoder().encode(sitzung) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func laden() -> SupabaseSitzung? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(SupabaseSitzung.self, from: data)
    }

    static func hatGueltigeSitzung() -> Bool {
        guard let sitzung = laden() else { return false }
        if let expiresAt = sitzung.expiresAt, Date() >= expiresAt {
            loeschen()
            return false
        }
        return true
    }

    static func loeschen() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    static func gueltigesAccessToken() async throws -> String {
        guard let sitzung = laden() else {
            throw SupabaseSyncFehler.server("Keine Cloud-Sitzung vorhanden. Bitte zuerst anmelden.")
        }

        if let expiresAt = sitzung.expiresAt, Date() >= expiresAt {
            loeschen()
            throw SupabaseSyncFehler.server("Cloud-Sitzung abgelaufen. Bitte erneut anmelden.")
        }

        return sitzung.accessToken
    }
}

private enum SupabaseSyncFehler: LocalizedError {
    case ungueltigeKonfiguration
    case ungueltigeAntwort
    case server(String)

    var errorDescription: String? {
        switch self {
        case .ungueltigeKonfiguration:
            return "Supabase ist nicht korrekt konfiguriert."
        case .ungueltigeAntwort:
            return "Ungueltige Antwort vom Cloud-Server."
        case .server(let text):
            return text
        }
    }
}

private enum SupabaseStorageFehler: LocalizedError {
    case ungueltigeKonfiguration
    case ungueltigeURL
    case uploadFehler(String)
    case downloadFehler(String)

    var errorDescription: String? {
        switch self {
        case .ungueltigeKonfiguration:
            return "Supabase Storage ist nicht korrekt konfiguriert."
        case .ungueltigeURL:
            return "Storage-URL ist ungueltig."
        case .uploadFehler(let text):
            return "Upload fehlgeschlagen: \(text)"
        case .downloadFehler(let text):
            return "Storage-Zugriff fehlgeschlagen: \(text)"
        }
    }
}

private enum SupabaseAuthClient {
    static func login(email: String, passwort: String) async throws -> SupabaseLoginAntwort {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseSyncFehler.ungueltigeKonfiguration
        }

        guard let url = URL(string: "\(SupabaseProjektKonfiguration.urlString)/auth/v1/token?grant_type=password") else {
            throw SupabaseSyncFehler.ungueltigeAntwort
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "email": email,
            "password": passwort,
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard (200 ... 299).contains(status) else {
            if let fehler = try? JSONDecoder().decode(SupabaseFehlerAntwort.self, from: data) {
                let text = fehler.error_description ?? fehler.message ?? fehler.msg ?? "Login fehlgeschlagen (HTTP \(status))."
                throw SupabaseSyncFehler.server(text)
            }
            let text = String(data: data, encoding: .utf8) ?? "Login fehlgeschlagen (HTTP \(status))."
            throw SupabaseSyncFehler.server(text)
        }

        do {
            return try JSONDecoder().decode(SupabaseLoginAntwort.self, from: data)
        } catch {
            throw SupabaseSyncFehler.ungueltigeAntwort
        }
    }
}

private struct SupabaseMitarbeiterFreigabe: Decodable {
    let email: String
    let rolle: String
    let freigabe_code: String?
    let ist_aktiv: Bool?
}

private enum SupabaseMitarbeiterFreigabeClient {
    private static let tabellenName = "mitarbeiter_freigaben"

    static func ladeAlleFreigaben(accessToken: String) async throws -> [SupabaseMitarbeiterFreigabe] {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseSyncFehler.ungueltigeKonfiguration
        }

        guard let url = URL(string: "\(SupabaseProjektKonfiguration.urlString)/rest/v1/\(tabellenName)?select=email,rolle,freigabe_code,ist_aktiv&order=email.asc") else {
            throw SupabaseSyncFehler.ungueltigeAntwort
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        try SupabaseFahrzeugSyncClient.pruefeAntwort(data: data, response: response)

        return try JSONDecoder().decode([SupabaseMitarbeiterFreigabe].self, from: data)
    }

    static func speichereFreigabe(email: String, rolle: String, code: String, accessToken: String) async throws {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseSyncFehler.ungueltigeKonfiguration
        }

        guard let url = URL(string: "\(SupabaseProjektKonfiguration.urlString)/rest/v1/\(tabellenName)?on_conflict=email") else {
            throw SupabaseSyncFehler.ungueltigeAntwort
        }

        let payload: [String: Any] = [
            "email": email,
            "rolle": rolle,
            "freigabe_code": code,
            "ist_aktiv": true,
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("resolution=merge-duplicates,return=representation", forHTTPHeaderField: "Prefer")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        try SupabaseFahrzeugSyncClient.pruefeAntwort(data: data, response: response)
    }

    static func validiereFreigabe(email: String, code: String) async throws -> SupabaseMitarbeiterFreigabe {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseSyncFehler.ungueltigeKonfiguration
        }

        guard let url = URL(string: "\(SupabaseProjektKonfiguration.urlString)/rest/v1/rpc/validiere_mitarbeiter_freigabe") else {
            throw SupabaseSyncFehler.ungueltigeAntwort
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(SupabaseProjektKonfiguration.anonKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "email_input": email,
            "code_input": code,
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        try SupabaseFahrzeugSyncClient.pruefeAntwort(data: data, response: response)

        if let array = try? JSONDecoder().decode([SupabaseMitarbeiterFreigabe].self, from: data),
           let erster = array.first {
            return erster
        }

        if let einzel = try? JSONDecoder().decode(SupabaseMitarbeiterFreigabe.self, from: data) {
            return einzel
        }

        throw SupabaseSyncFehler.server("Freigabecode ungueltig oder Cloud-Freigabe nicht eingerichtet.")
    }
}

private enum SupabaseFahrzeugMapper {
    private static let isoFormatterMitMillis: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoFormatterOhneMillis: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func payload(_ fahrzeug: Fahrzeug) -> [String: Any] {
        [
            "erstellt_am": isoString(fahrzeug.erstelltAm) ?? NSNull(),
            "fahrzeug_nummer": fahrzeug.fahrzeugNummer,
            "brief_nummer": fahrzeug.briefNummer,
            "marke": fahrzeug.marke,
            "d1_typ": fahrzeug.d1Typ,
            "modell": fahrzeug.modell,
            "hsn": fahrzeug.hsn,
            "tsn": fahrzeug.tsn,
            "baujahr": fahrzeug.baujahr,
            "fahrgestellnummer": fahrzeug.fahrgestellnummer,
            "hubraum_ccm": fahrzeug.hubraumCCM,
            "standort": fahrzeug.standort,
            "einkaufspreis": fahrzeug.einkaufspreis,
            "verkaufspreis": fahrzeug.verkaufspreis ?? NSNull(),
            "verkauft": fahrzeug.verkauft,
            "verkaufsdatum": isoString(fahrzeug.verkaufsdatum) ?? NSNull(),
            "farbe": fahrzeug.farbe,
            "kraftstoff": fahrzeug.kraftstoff,
            "kilometerstand": fahrzeug.kilometerstand,
            "vorbesitzer": fahrzeug.vorbesitzer,
            "bereifung": fahrzeug.bereifung,
            "tuev": fahrzeug.tuev,
            "notiz": fahrzeug.notiz,
            "fahrzeug_kategorie": fahrzeug.fahrzeugKategorie,
            "karosserieform": fahrzeug.karosserieform,
            "getriebe": fahrzeug.getriebe,
            "leistung_ps": fahrzeug.leistungPS,
            "ausstattungsmerkmale": fahrzeug.ausstattungsmerkmale,
            "unfall_status": fahrzeug.unfallStatus ?? NSNull(),
            "ist_reserviert": fahrzeug.istReserviert,
            "reserviert_am": isoString(fahrzeug.reserviertAm) ?? NSNull(),
            "reservierung_anrede": fahrzeug.reservierungAnrede,
            "reservierung_vorname": fahrzeug.reservierungVorname,
            "reservierung_nachname": fahrzeug.reservierungNachname,
            "reservierung_strasse": fahrzeug.reservierungStrasse,
            "reservierung_plz": fahrzeug.reservierungPlz,
            "reservierung_ort": fahrzeug.reservierungOrt,
            "reservierung_telefon": fahrzeug.reservierungTelefon,
            "reservierung_email": fahrzeug.reservierungEmail,
            "reservierung_geburtsdatum": isoString(fahrzeug.reservierungGeburtsdatum) ?? NSNull(),
            "reservierung_ausweisnummer": fahrzeug.reservierungAusweisnummer,
            "reservierung_kaufpreis": fahrzeug.reservierungKaufpreis ?? NSNull(),
            "reservierung_notiz": fahrzeug.reservierungNotiz,
            "ist_archiviert": fahrzeug.istArchiviert,
            "archiviert_am": isoString(fahrzeug.archiviertAm) ?? NSNull(),
            "archiv_grund": fahrzeug.archivGrund,
        ]
    }

    static func fahrgestellnummer(from row: [String: Any]) -> String {
        string(row, key: "fahrgestellnummer")
    }

    static func neuesFahrzeug(from row: [String: Any]) -> Fahrzeug {
        Fahrzeug(
            erstelltAm: date(row, key: "erstellt_am") ?? Date.now,
            fahrzeugNummer: int(row, key: "fahrzeug_nummer"),
            briefNummer: string(row, key: "brief_nummer"),
            marke: string(row, key: "marke"),
            d1Typ: string(row, key: "d1_typ"),
            modell: string(row, key: "modell"),
            hsn: string(row, key: "hsn"),
            tsn: string(row, key: "tsn"),
            baujahr: int(row, key: "baujahr"),
            fahrgestellnummer: string(row, key: "fahrgestellnummer"),
            hubraumCCM: string(row, key: "hubraum_ccm"),
            standort: string(row, key: "standort"),
            einkaufspreis: double(row, key: "einkaufspreis"),
            verkaufspreis: optionalDouble(row, key: "verkaufspreis"),
            verkauft: bool(row, key: "verkauft"),
            verkaufsdatum: date(row, key: "verkaufsdatum"),
            farbe: string(row, key: "farbe"),
            kraftstoff: string(row, key: "kraftstoff"),
            kilometerstand: int(row, key: "kilometerstand"),
            vorbesitzer: string(row, key: "vorbesitzer"),
            bereifung: string(row, key: "bereifung"),
            tuev: string(row, key: "tuev"),
            notiz: string(row, key: "notiz"),
            fahrzeugKategorie: string(row, key: "fahrzeug_kategorie"),
            karosserieform: string(row, key: "karosserieform"),
            getriebe: string(row, key: "getriebe"),
            leistungPS: int(row, key: "leistung_ps"),
            ausstattungsmerkmale: string(row, key: "ausstattungsmerkmale"),
            unfallStatus: optionalString(row, key: "unfall_status"),
            istReserviert: bool(row, key: "ist_reserviert"),
            reserviertAm: date(row, key: "reserviert_am"),
            reservierungAnrede: string(row, key: "reservierung_anrede"),
            reservierungVorname: string(row, key: "reservierung_vorname"),
            reservierungNachname: string(row, key: "reservierung_nachname"),
            reservierungStrasse: string(row, key: "reservierung_strasse"),
            reservierungPlz: string(row, key: "reservierung_plz"),
            reservierungOrt: string(row, key: "reservierung_ort"),
            reservierungTelefon: string(row, key: "reservierung_telefon"),
            reservierungEmail: string(row, key: "reservierung_email"),
            reservierungGeburtsdatum: date(row, key: "reservierung_geburtsdatum"),
            reservierungAusweisnummer: string(row, key: "reservierung_ausweisnummer"),
            reservierungKaufpreis: optionalDouble(row, key: "reservierung_kaufpreis"),
            reservierungNotiz: string(row, key: "reservierung_notiz"),
            istArchiviert: bool(row, key: "ist_archiviert"),
            archiviertAm: date(row, key: "archiviert_am"),
            archivGrund: string(row, key: "archiv_grund")
        )
    }

    static func wende(row: [String: Any], auf fahrzeug: Fahrzeug) {
        fahrzeug.erstelltAm = date(row, key: "erstellt_am") ?? fahrzeug.erstelltAm
        fahrzeug.fahrzeugNummer = int(row, key: "fahrzeug_nummer")
        fahrzeug.briefNummer = string(row, key: "brief_nummer")
        fahrzeug.marke = string(row, key: "marke")
        fahrzeug.d1Typ = string(row, key: "d1_typ")
        fahrzeug.modell = string(row, key: "modell")
        fahrzeug.hsn = string(row, key: "hsn")
        fahrzeug.tsn = string(row, key: "tsn")
        fahrzeug.baujahr = int(row, key: "baujahr")
        fahrzeug.fahrgestellnummer = string(row, key: "fahrgestellnummer")
        fahrzeug.hubraumCCM = string(row, key: "hubraum_ccm")
        fahrzeug.standort = string(row, key: "standort")
        fahrzeug.einkaufspreis = double(row, key: "einkaufspreis")
        fahrzeug.verkaufspreis = optionalDouble(row, key: "verkaufspreis")
        fahrzeug.verkauft = bool(row, key: "verkauft")
        fahrzeug.verkaufsdatum = date(row, key: "verkaufsdatum")
        fahrzeug.farbe = string(row, key: "farbe")
        fahrzeug.kraftstoff = string(row, key: "kraftstoff")
        fahrzeug.kilometerstand = int(row, key: "kilometerstand")
        fahrzeug.vorbesitzer = string(row, key: "vorbesitzer")
        fahrzeug.bereifung = string(row, key: "bereifung")
        fahrzeug.tuev = string(row, key: "tuev")
        fahrzeug.notiz = string(row, key: "notiz")
        fahrzeug.fahrzeugKategorie = string(row, key: "fahrzeug_kategorie")
        fahrzeug.karosserieform = string(row, key: "karosserieform")
        fahrzeug.getriebe = string(row, key: "getriebe")
        fahrzeug.leistungPS = int(row, key: "leistung_ps")
        fahrzeug.ausstattungsmerkmale = string(row, key: "ausstattungsmerkmale")
        fahrzeug.unfallStatus = optionalString(row, key: "unfall_status")
        fahrzeug.istReserviert = bool(row, key: "ist_reserviert")
        fahrzeug.reserviertAm = date(row, key: "reserviert_am")
        fahrzeug.reservierungAnrede = string(row, key: "reservierung_anrede")
        fahrzeug.reservierungVorname = string(row, key: "reservierung_vorname")
        fahrzeug.reservierungNachname = string(row, key: "reservierung_nachname")
        fahrzeug.reservierungStrasse = string(row, key: "reservierung_strasse")
        fahrzeug.reservierungPlz = string(row, key: "reservierung_plz")
        fahrzeug.reservierungOrt = string(row, key: "reservierung_ort")
        fahrzeug.reservierungTelefon = string(row, key: "reservierung_telefon")
        fahrzeug.reservierungEmail = string(row, key: "reservierung_email")
        fahrzeug.reservierungGeburtsdatum = date(row, key: "reservierung_geburtsdatum")
        fahrzeug.reservierungAusweisnummer = string(row, key: "reservierung_ausweisnummer")
        fahrzeug.reservierungKaufpreis = optionalDouble(row, key: "reservierung_kaufpreis")
        fahrzeug.reservierungNotiz = string(row, key: "reservierung_notiz")
        fahrzeug.istArchiviert = bool(row, key: "ist_archiviert")
        fahrzeug.archiviertAm = date(row, key: "archiviert_am")
        fahrzeug.archivGrund = string(row, key: "archiv_grund")
    }

    private static func isoString(_ date: Date?) -> String? {
        guard let date else { return nil }
        return isoFormatterMitMillis.string(from: date)
    }

    private static func string(_ row: [String: Any], key: String) -> String {
        optionalString(row, key: key) ?? ""
    }

    private static func optionalString(_ row: [String: Any], key: String) -> String? {
        if let value = row[key] as? String {
            return value
        }
        if let number = row[key] as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    private static func int(_ row: [String: Any], key: String) -> Int {
        if let value = row[key] as? Int { return value }
        if let value = row[key] as? Double { return Int(value) }
        if let value = row[key] as? NSNumber { return value.intValue }
        if let value = row[key] as? String, let intValue = Int(value) { return intValue }
        return 0
    }

    private static func double(_ row: [String: Any], key: String) -> Double {
        optionalDouble(row, key: key) ?? 0
    }

    private static func optionalDouble(_ row: [String: Any], key: String) -> Double? {
        if row[key] is NSNull { return nil }
        if let value = row[key] as? Double { return value }
        if let value = row[key] as? NSNumber { return value.doubleValue }
        if let value = row[key] as? String { return Double(value) }
        return nil
    }

    private static func bool(_ row: [String: Any], key: String) -> Bool {
        if let value = row[key] as? Bool { return value }
        if let value = row[key] as? NSNumber { return value.boolValue }
        if let value = row[key] as? String { return ["true", "1", "ja"].contains(value.lowercased()) }
        return false
    }

    private static func date(_ row: [String: Any], key: String) -> Date? {
        guard let value = row[key] as? String, !value.isEmpty else { return nil }
        return isoFormatterMitMillis.date(from: value) ?? isoFormatterOhneMillis.date(from: value)
    }
}

private enum CloudSyncBereich: String, CaseIterable, Identifiable {
    case bestand
    case reserviert
    case verkauft

    var id: String { rawValue }

    var tabellenName: String {
        switch self {
        case .bestand:
            return "fahrzeuge_bestand"
        case .reserviert:
            return "fahrzeuge_reserviert"
        case .verkauft:
            return "fahrzeuge_verkauft"
        }
    }

    var titel: String {
        switch self {
        case .bestand:
            return "Aktueller Bestand"
        case .reserviert:
            return "Reservierte Fahrzeuge"
        case .verkauft:
            return "Verkaufte Fahrzeuge"
        }
    }

    var untertitel: String {
        switch self {
        case .bestand:
            return "Nicht verkauft und nicht reserviert"
        case .reserviert:
            return "Reserviert, aber noch nicht verkauft"
        case .verkauft:
            return "Abgeschlossene Verkaeufe"
        }
    }

    var systemImage: String {
        switch self {
        case .bestand:
            return "car.fill"
        case .reserviert:
            return "person.badge.clock.fill"
        case .verkauft:
            return "checkmark.seal.fill"
        }
    }

    var tint: Color {
        switch self {
        case .bestand:
            return AppTheme.primaryBlue
        case .reserviert:
            return AppTheme.accentAmber
        case .verkauft:
            return AppTheme.accentMint
        }
    }

    func enthaelt(_ fahrzeug: Fahrzeug) -> Bool {
        switch self {
        case .bestand:
            return !fahrzeug.verkauft && !fahrzeug.istReserviert
        case .reserviert:
            return !fahrzeug.verkauft && fahrzeug.istReserviert
        case .verkauft:
            return fahrzeug.verkauft
        }
    }
}

private enum SupabaseFahrzeugSyncClient {
    static func ladeFahrzeuge(in bereich: CloudSyncBereich, accessToken: String) async throws -> [[String: Any]] {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseSyncFehler.ungueltigeKonfiguration
        }

        var komponenten = URLComponents(string: "\(SupabaseProjektKonfiguration.urlString)/rest/v1/\(bereich.tabellenName)")
        komponenten?.queryItems = [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "order", value: "fahrzeug_nummer.asc"),
        ]

        guard let url = komponenten?.url else {
            throw SupabaseSyncFehler.ungueltigeAntwort
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        try pruefeAntwort(data: data, response: response)

        guard let json = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw SupabaseSyncFehler.ungueltigeAntwort
        }
        return json
    }

    static func ladeAlleBereiche(accessToken: String) async throws -> [CloudSyncBereich: [[String: Any]]] {
        var ergebnis: [CloudSyncBereich: [[String: Any]]] = [:]
        for bereich in CloudSyncBereich.allCases {
            ergebnis[bereich] = try await ladeFahrzeuge(in: bereich, accessToken: accessToken)
        }
        return ergebnis
    }

    static func speichereAlleBereiche(_ fahrzeuge: [Fahrzeug], accessToken: String) async throws -> [CloudSyncBereich: Int] {
        let syncFaehigeFahrzeuge = fahrzeuge.filter { !$0.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let alleFINs = syncFaehigeFahrzeuge.map { $0.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines) }

        for bereich in CloudSyncBereich.allCases {
            try await loescheFahrzeuge(finListe: alleFINs, aus: bereich, accessToken: accessToken)
        }

        var ergebnis: [CloudSyncBereich: Int] = [:]
        for bereich in CloudSyncBereich.allCases {
            let gefiltert = syncFaehigeFahrzeuge.filter { bereich.enthaelt($0) }
            ergebnis[bereich] = try await speichereFahrzeuge(gefiltert, in: bereich, accessToken: accessToken)
        }
        return ergebnis
    }

    static func speichereFahrzeuge(_ fahrzeuge: [Fahrzeug], in bereich: CloudSyncBereich, accessToken: String) async throws -> Int {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseSyncFehler.ungueltigeKonfiguration
        }

        guard !fahrzeuge.isEmpty else { return 0 }

        let payload = fahrzeuge.map(SupabaseFahrzeugMapper.payload)
        guard let url = URL(string: "\(SupabaseProjektKonfiguration.urlString)/rest/v1/\(bereich.tabellenName)?on_conflict=fahrgestellnummer") else {
            throw SupabaseSyncFehler.ungueltigeAntwort
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("resolution=merge-duplicates,return=representation", forHTTPHeaderField: "Prefer")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        try pruefeAntwort(data: data, response: response)
        return fahrzeuge.count
    }

    static func loescheFahrzeuge(finListe: [String], aus bereich: CloudSyncBereich, accessToken: String) async throws {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseSyncFehler.ungueltigeKonfiguration
        }

        let eindeutigeFINs = Array(Set(finListe.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
        guard !eindeutigeFINs.isEmpty else { return }

        let finWert = "(\(eindeutigeFINs.map { "\"\($0)\"" }.joined(separator: ",")))"
        var komponenten = URLComponents(string: "\(SupabaseProjektKonfiguration.urlString)/rest/v1/\(bereich.tabellenName)")
        komponenten?.queryItems = [URLQueryItem(name: "fahrgestellnummer", value: "in.\(finWert)")]

        guard let url = komponenten?.url else {
            throw SupabaseSyncFehler.ungueltigeAntwort
        }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        try pruefeAntwort(data: data, response: response)
    }

    static func pruefeAntwort(data: Data, response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ... 299).contains(status) else {
            if let fehler = try? JSONDecoder().decode(SupabaseFehlerAntwort.self, from: data) {
                let text = fehler.error_description ?? fehler.message ?? fehler.msg ?? "Cloud-Zugriff fehlgeschlagen (HTTP \(status))."
                throw SupabaseSyncFehler.server(text)
            }

            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                throw SupabaseSyncFehler.server(text)
            }

            throw SupabaseSyncFehler.server("Cloud-Zugriff fehlgeschlagen (HTTP \(status)).")
        }
    }
}

// MARK: - Supabase Storage Client für Bilder und PDFs
private enum SupabaseStorageClient {
    private static let bucketName = "fahrzeuge-medien"

    struct StorageDatei: Decodable {
        let name: String
    }

    static func uploadDatei(pfad: String, daten: Data, contentType: String, accessToken: String) async throws {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseStorageFehler.ungueltigeKonfiguration
        }

        guard let url = URL(string: "\(SupabaseProjektKonfiguration.urlString)/storage/v1/object/\(bucketName)/\(pfad)") else {
            throw SupabaseStorageFehler.ungueltigeURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("true", forHTTPHeaderField: "x-upsert")
        request.httpBody = daten

        let (responseData, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard (200 ... 299).contains(status) else {
            let fehlermsg = String(data: responseData, encoding: .utf8) ?? "HTTP \(status)"
            throw SupabaseStorageFehler.uploadFehler(fehlermsg)
        }
    }

    static func listeDateien(fahrzeugFIN: String, accessToken: String) async throws -> [String] {
        let bilder = try await listeDateien(prefix: "\(fahrzeugFIN)/image/", accessToken: accessToken)
        let dokumente = try await listeDateien(prefix: "\(fahrzeugFIN)/pdf/", accessToken: accessToken)
        return (bilder + dokumente).sorted()
    }

    private static func listeDateien(prefix: String, accessToken: String) async throws -> [String] {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseStorageFehler.ungueltigeKonfiguration
        }

        guard let url = URL(string: "\(SupabaseProjektKonfiguration.urlString)/storage/v1/object/list/\(bucketName)") else {
            throw SupabaseStorageFehler.ungueltigeURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "prefix": prefix,
            "limit": 1000,
            "offset": 0,
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard (200 ... 299).contains(status) else {
            let fehlermsg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw SupabaseStorageFehler.downloadFehler(fehlermsg)
        }

        let dateien = try JSONDecoder().decode([StorageDatei].self, from: data)
        return dateien.map { prefix + $0.name }.sorted()
    }

    static func downloadDatei(pfad: String, accessToken: String) async throws -> Data {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseStorageFehler.ungueltigeKonfiguration
        }

        guard let url = URL(string: "\(SupabaseProjektKonfiguration.urlString)/storage/v1/object/\(bucketName)/\(pfad)") else {
            throw SupabaseStorageFehler.ungueltigeURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard (200 ... 299).contains(status) else {
            let fehlermsg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw SupabaseStorageFehler.downloadFehler(fehlermsg)
        }

        return data
    }

    static func loescheDatei(pfad: String, accessToken: String) async throws {
        guard SupabaseProjektKonfiguration.istGueltig else {
            throw SupabaseStorageFehler.ungueltigeKonfiguration
        }

        guard let url = URL(string: "\(SupabaseProjektKonfiguration.urlString)/storage/v1/object/\(bucketName)/\(pfad)") else {
            throw SupabaseStorageFehler.ungueltigeURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue(SupabaseProjektKonfiguration.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard (200 ... 299).contains(status) else {
            let fehlermsg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw SupabaseStorageFehler.downloadFehler(fehlermsg)
        }
    }
}

// MARK: - Auto-Sync Management
private enum SupabaseSyncAutomat {
    private static let lastSyncKey = "supabase.last.sync.timestamp"
    private static let syncIntervalSeconds: TimeInterval = 300  // 5 Minuten
    
    static func solleSynchen() -> Bool {
        if let lastSync = UserDefaults.standard.object(forKey: lastSyncKey) as? Date {
            return Date().timeIntervalSince(lastSync) >= syncIntervalSeconds
        }
        return true
    }
    
    static func markiereSyncAlsDone() {
        UserDefaults.standard.set(Date(), forKey: lastSyncKey)
    }
    
    static func letzteSyncZeit() -> Date? {
        UserDefaults.standard.object(forKey: lastSyncKey) as? Date
    }
}

// MARK: - Benutzer-Rollen für Role-Based Access Control
enum SupabaseBenutzerRollen: String, CaseIterable {
    case chef = "chef"              // Volle Berechtigungen
    case verkaeufer = "verkaeufer"  // Nur Lesezugriff und begrenzte Änderungen
    
    var label: String {
        switch self {
        case .chef:
            return "Geschäftsführer/Chef"
        case .verkaeufer:
            return "Verkäufer"
        }
    }
    
    var beschreibung: String {
        switch self {
        case .chef:
            return "Volle Kontrolle: Fahrzeuge erstellen/bearbeiten/löschen, Cloud-Sync, Mitarbeiter verwalten"
        case .verkaeufer:
            return "Eingeschränkt: Fahrzeuge anzeigen und Reservierungen bearbeiten, kein Cloud-Sync"
        }
    }
    
    var hatSchreibzugriff: Bool {
        switch self {
        case .chef:
            return true
        case .verkaeufer:
            return false
        }
    }
    
    var hatCloudZugriff: Bool {
        switch self {
        case .chef:
            return true
        case .verkaeufer:
            return false
        }
    }
}

enum AppTheme {
    static let primaryBlue = Color.blue
    static let primaryRed = Color.red
    static let darkGray = Color.gray.opacity(0.8)
    static let accentTeal = Color(red: 0.06, green: 0.63, blue: 0.66)
    static let accentAmber = Color(red: 0.95, green: 0.59, blue: 0.16)
    static let accentMint = Color(red: 0.24, green: 0.72, blue: 0.52)
    static let cardSurface = Color(red: 0.98, green: 0.99, blue: 1.0)
}

private struct KartenStyleModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

extension View {
    func kartenStyle() -> some View {
        modifier(KartenStyleModifier())
    }
}

private func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}


func clampCGFloat(_ val: CGFloat, _ min: CGFloat, _ max: CGFloat) -> CGFloat {
    return Swift.min(Swift.max(val, min), max)
}

struct DokumentVorschauEintrag: Identifiable {
    let id = UUID()
    let data: Data
    let titel: String
    let istPDF: Bool
}

enum MenuTile: String, CaseIterable, Identifiable {
    case wareneingang = "Autos Eingang"
    case warenausgang = "Autos Ausgang"
    case bestandsliste = "Autos Bestand"
    case einkaufsliste = "Autos Archiv"
    case einstellungen = "Einstellungen"
    case hilfe = "Hilfe"

    var id: String { rawValue }

    var iconName: String {
        switch self {
        case .wareneingang: return "arrow.down.circle.fill"
        case .warenausgang: return "arrow.up.circle.fill"
        case .bestandsliste: return "list.bullet.clipboard.fill"
        case .einkaufsliste: return "archivebox.fill"
        case .einstellungen: return "gear"
        case .hilfe: return "questionmark.circle.fill"
        }
    }
}

enum MitarbeiterFreigabe: String, CaseIterable, Identifiable {
    case wareneingang
    case warenausgang
    case bestandsliste
    case einkaufsliste
    case settingsAllgemein = "settings.allgemein"
    case settingsDarstellung = "settings.darstellung"
    case settingsEingabemasken = "settings.eingabemasken"
    case settingsFahrzeugkategorien = "settings.fahrzeugkategorien"
    case settingsAusstattung = "settings.ausstattung"
    case settingsAdminZentrum = "settings.adminzentrum"
    case settingsMitarbeiterAnmeldung = "settings.mitarbeiteranmeldung"
    case settingsMeineFreigaben = "settings.meinefreigaben"
    case settingsCloudZusammenarbeit = "settings.cloudzusammenarbeit"
    case settingsMedienSyncStatus = "settings.mediensyncstatus"
    case settingsDatenmanagement = "settings.datenmanagement"
    case settingsUeber = "settings.ueber"

    var id: String { rawValue }

    var titel: String {
        switch self {
        case .wareneingang: return "Autos Eingang"
        case .warenausgang: return "Autos Ausgang"
        case .bestandsliste: return "Autos Bestand"
        case .einkaufsliste: return "Autos Archiv"
        case .settingsAllgemein: return "Einstellungen: Allgemein"
        case .settingsDarstellung: return "Einstellungen: Darstellung"
        case .settingsEingabemasken: return "Einstellungen: Eingabemasken"
        case .settingsFahrzeugkategorien: return "Einstellungen: Fahrzeugkategorien"
        case .settingsAusstattung: return "Einstellungen: Ausstattung"
        case .settingsAdminZentrum: return "Einstellungen: Admin-Zentrum"
        case .settingsMitarbeiterAnmeldung: return "Einstellungen: Mitarbeiter-Anmeldung"
        case .settingsMeineFreigaben: return "Einstellungen: Meine Freigaben"
        case .settingsCloudZusammenarbeit: return "Einstellungen: Cloud Zusammenarbeit"
        case .settingsMedienSyncStatus: return "Einstellungen: Medien-Sync Status"
        case .settingsDatenmanagement: return "Einstellungen: Datenmanagement"
        case .settingsUeber: return "Einstellungen: Ueber"
        }
    }

    var istEinstellungenEintrag: Bool {
        switch self {
        case .wareneingang, .warenausgang, .bestandsliste, .einkaufsliste:
            return false
        default:
            return true
        }
    }
    var istImmerVerfuegbar: Bool {
        self == .settingsAdminZentrum
    }

    var tile: MenuTile {
        switch self {
        case .wareneingang: return .wareneingang
        case .warenausgang: return .warenausgang
        case .bestandsliste: return .bestandsliste
        case .einkaufsliste: return .einkaufsliste
        case .settingsAllgemein, .settingsDarstellung, .settingsEingabemasken,
             .settingsFahrzeugkategorien, .settingsAusstattung, .settingsAdminZentrum,
             .settingsMitarbeiterAnmeldung, .settingsMeineFreigaben,
             .settingsCloudZusammenarbeit, .settingsMedienSyncStatus,
             .settingsDatenmanagement, .settingsUeber:
            return .einstellungen
        }
    }
}

private let freigabenSettingsKonfiguriertToken = "__settings_configured__"

private func alleEinstellungenFreigaben() -> Set<String> {
    Set(MitarbeiterFreigabe.allCases.filter(\.istEinstellungenEintrag).map(\.rawValue))
}

private func bearbeitbareFreigaben() -> [MitarbeiterFreigabe] {
    MitarbeiterFreigabe.allCases.filter { !$0.istImmerVerfuegbar }
}

private func effektiveFreigaben(csv: String, rolle: String) -> Set<String> {
    var freigaben: Set<String>
    let csvTrimmed = csv.trimmingCharacters(in: .whitespacesAndNewlines)

    if csvTrimmed.isEmpty {
        freigaben = standardFreigaben(rolle: rolle)
    } else {
        freigaben = parseFreigabenCSV(csvTrimmed)
    }

    let settingsFreigaben = alleEinstellungenFreigaben()
    let hatMarker = freigaben.contains(freigabenSettingsKonfiguriertToken)
    let hatSettingsEintrag = !freigaben.intersection(settingsFreigaben).isEmpty

    if !hatMarker && !hatSettingsEintrag {
        freigaben.formUnion(settingsFreigaben)
    }

    freigaben.remove(freigabenSettingsKonfiguriertToken)
    return freigaben
}

private func parseFreigabenCSV(_ csv: String) -> Set<String> {
    let teile = csv
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    return Set(teile)
}

private func makeFreigabenCSV(_ werte: Set<String>) -> String {
    werte.sorted().joined(separator: ",")
}

private func standardFreigaben(rolle: String) -> Set<String> {
    if rolle == SupabaseBenutzerRollen.chef.rawValue {
        return Set(MitarbeiterFreigabe.allCases.map(\.rawValue))
    }
    var freigaben: Set<String> = [
        MitarbeiterFreigabe.warenausgang.rawValue,
        MitarbeiterFreigabe.bestandsliste.rawValue,
    ]
    freigaben.formUnion(alleEinstellungenFreigaben())
    return freigaben
}

enum FahrzeugEingabeAbschnitt: String, CaseIterable, Identifiable {
    case bilder
    case dokumente
    case fahrzeugdaten
    case kategorieTyp
    case fahrzeugdetails
    case ausstattung
    case notizen

    var id: String { rawValue }

    var titel: String {
        switch self {
        case .bilder: return "Fahrzeugbilder"
        case .dokumente: return "Fahrzeugdokumente"
        case .fahrzeugdaten: return "Fahrzeugdaten"
        case .kategorieTyp: return "Kategorie und Typ"
        case .fahrzeugdetails: return "Fahrzeugdetails"
        case .ausstattung: return "Ausstattung"
        case .notizen: return "Notizen"
        }
    }

    static var standardReihenfolge: [FahrzeugEingabeAbschnitt] {
        [.bilder, .dokumente, .fahrzeugdaten, .kategorieTyp, .fahrzeugdetails, .ausstattung, .notizen]
    }
}

private func parseFahrzeugEingabeAbschnittReihenfolgeCSV(_ csv: String) -> [FahrzeugEingabeAbschnitt] {
    let teile = csv
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }

    var gesehen = Set<String>()
    var reihenfolge: [FahrzeugEingabeAbschnitt] = []

    for teil in teile {
        guard let abschnitt = FahrzeugEingabeAbschnitt(rawValue: teil) else { continue }
        guard !gesehen.contains(abschnitt.rawValue) else { continue }
        gesehen.insert(abschnitt.rawValue)
        reihenfolge.append(abschnitt)
    }

    for abschnitt in FahrzeugEingabeAbschnitt.standardReihenfolge where !gesehen.contains(abschnitt.rawValue) {
        reihenfolge.append(abschnitt)
    }

    return reihenfolge
}

private func makeFahrzeugEingabeAbschnittReihenfolgeCSV(_ reihenfolge: [FahrzeugEingabeAbschnitt]) -> String {
    reihenfolge.map(\.rawValue).joined(separator: ",")
}

enum FahrzeugOptionen {
    static let marken = [
        "Audi", "BMW", "Citroen", "Cupra", "Dacia", "Fiat", "Ford", "Honda",
        "Hyundai", "Kia", "Mazda", "Mercedes-Benz", "Mini", "Nissan", "Opel",
        "Peugeot", "Porsche", "Renault", "Seat", "Skoda", "Tesla", "Toyota",
        "Volkswagen", "Volvo",
    ]

    static let kategorien = [
        "Gebrauchtwagen", "Jahreswagen", "Neuwagen", "Vorfuehrfahrzeug",
        "Kleinwagen", "Limousine", "Kombi", "SUV/Gelaendewagen/Pickup",
        "Van/Kleinbus", "Sportwagen/Coupe", "Cabrio/Roadster", "Transporter",
    ]

    static let karosserieformen = [
        "Kleinwagen", "Limousine", "Kombi", "SUV/Gelaendewagen/Pickup",
        "Van/Kleinbus", "Cabrio/Roadster", "Coupe", "Transporter",
    ]

    static let getriebe = ["Schaltgetriebe", "Automatik", "Halbautomatik"]
    static let kraftstoffe = ["Benzin", "Diesel", "Elektro", "Hybrid", "Erdgas", "Sonstige"]
    static let ausstattungsmerkmale = [
        "Navigationssystem", "Sitzheizung", "Lederausstattung", "Panoramadach",
        "Rueckfahrkamera", "Parkassistent", "Head-up-Display", "LED-Scheinwerfer",
        "Tempomat", "Abstandstempomat", "Allrad", "Anhaengerkupplung",
        "Klimaautomatik", "Apple CarPlay", "Android Auto", "Standheizung",
    ]
}

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var fahrzeuge: [Fahrzeug]
    @Query private var einstellungen: [AppEinstellung]
    @Query private var benutzerKonten: [AppBenutzer]
    @State private var selectedTile: MenuTile?
    @State private var autoSyncTask: Task<Void, Never>?
    @State private var autoSyncLaeuft = false
    @State private var letzterAutoSyncFingerprint = ""

    private let tiles: [MenuTile] = [.wareneingang, .warenausgang, .bestandsliste, .einkaufsliste, .einstellungen, .hilfe]
    private var aktiveEinstellung: AppEinstellung? { einstellungen.first }

        private var niemandAngemeldet: Bool {
            guard let s = aktiveEinstellung else { return true }
            return s.benutzerEmailLokal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !s.adminModusAktiv
        }

    private var sichtbareTiles: [MenuTile] {
        guard let s = aktiveEinstellung else { return tiles }

        if s.benutzerRolle == SupabaseBenutzerRollen.chef.rawValue {
            return tiles
        }

        let email = s.benutzerEmailLokal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let konto = benutzerKonten.first(where: { $0.email.lowercased() == email })
        let freigaben = effektiveFreigaben(
            csv: konto?.erlaubteBereicheCSV ?? "",
            rolle: s.benutzerRolle
        )

        return tiles.filter { tile in
            switch tile {
            case .einstellungen, .hilfe:
                return true
            case .wareneingang:
                return freigaben.contains(MitarbeiterFreigabe.wareneingang.rawValue)
            case .warenausgang:
                return freigaben.contains(MitarbeiterFreigabe.warenausgang.rawValue)
            case .bestandsliste:
                return freigaben.contains(MitarbeiterFreigabe.bestandsliste.rawValue)
            case .einkaufsliste:
                return freigaben.contains(MitarbeiterFreigabe.einkaufsliste.rawValue)
            }
        }
    }

    private var loginRollenIcon: (symbol: String, tint: Color) {
        guard let s = aktiveEinstellung else {
            return ("person.crop.circle.badge.questionmark", .secondary)
        }

        let email = s.benutzerEmailLokal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let adminEmail = s.adminEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let istAdmin = s.adminModusAktiv || (!adminEmail.isEmpty && email == adminEmail)

        if istAdmin {
            return ("crown.fill", AppTheme.accentAmber)
        }
        return ("person.fill", AppTheme.accentTeal)
    }

    private var cloudAngemeldet: Bool {
        guard let s = aktiveEinstellung else { return false }
        return s.cloudFreigegebenAufDiesemGeraet && SupabaseSitzungsspeicher.hatGueltigeSitzung()
    }

    private var cloudStatusFarbe: Color {
        cloudAngemeldet ? .green : .red
    }

    var body: some View {
        NavigationStack {
            Group {
                    if niemandAngemeldet {
                        NochNichtAngemeldetView()
                    } else {
                    VStack(alignment: .leading, spacing: 0) {
                        header

                        VStack(spacing: 20) {
                            LazyVGrid(columns: [
                                GridItem(.flexible(minimum: 100, maximum: .infinity), spacing: 15),
                                GridItem(.flexible(minimum: 100, maximum: .infinity), spacing: 15),
                            ], spacing: 15) {
                                ForEach(sichtbareTiles) { tile in
                                    Button {
                                        selectedTile = tile
                                    } label: {
                                        TileView(tile: tile)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 15)

                            HStack(spacing: 16) {
                                Image(systemName: "car.fill")
                                    .font(.title2)
                                    .foregroundStyle(AppTheme.primaryBlue)
                                    .frame(width: 40, height: 40)
                                    .background(Color.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(einstellungen.first?.haendlerName ?? "Auto Assistenz 2.0")
                                        .font(.subheadline)
                                        .foregroundStyle(AppTheme.primaryBlue)
                                    Text("Bestandsverwaltung fuer kleine Autohaendler")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    if let s = aktiveEinstellung {
                                        Text("Aktiver Benutzer: \(s.benutzerEmailLokal.isEmpty ? "unbekannt" : s.benutzerEmailLokal) · Rolle: \(s.benutzerRolle)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Spacer()

                                Image(systemName: "info.circle")
                                    .foregroundStyle(AppTheme.primaryRed)
                            }
                            .padding()
                            .frame(maxWidth: .infinity)
                            .background(Color(.systemBackground))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black, lineWidth: 1.5))
                            .cornerRadius(12)
                            .shadow(color: Color.gray.opacity(0.2), radius: 3, x: 0, y: 2)
                            .padding(.horizontal, 15)
                        }
                        .padding(.vertical, 15)

                        Spacer()
                    }
                }
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $selectedTile) { tile in
                destinationView(for: tile)
            }
            .onAppear {
                legeStandardEinstellungenAn()
                normalisiereSicherheitsstatusWennMoeglich()
                letzterAutoSyncFingerprint = autoSyncFingerprint
            }
            .onChange(of: autoSyncFingerprint) { _, neuerFingerprint in
                starteAutoSyncWennNoetig(fingerprint: neuerFingerprint)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: loginRollenIcon.symbol)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(loginRollenIcon.tint)
                .frame(width: 32, height: 32)
                .background(loginRollenIcon.tint.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            Spacer()

            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "car.2.fill")
                    .resizable()
                    .scaledToFit()
                    .frame(height: 32)
                    .foregroundStyle(AppTheme.primaryBlue)

                VStack(alignment: .leading, spacing: 0) {
                    Text("Auto Assistenz 2.0")
                        .font(.headline)
                    HStack(spacing: 0) {
                        Text("Auto")
                            .font(.custom("AvenirNext-Bold", size: 18))
                            .foregroundColor(Color(red: 0.0, green: 0.45, blue: 0.9))
                        Text("Style")
                            .font(.custom("AvenirNext-Bold", size: 18))
                            .foregroundColor(Color(red: 0.9, green: 0.1, blue: 0.2))
                    }
                }
            }
            .padding(.horizontal, 5)

            Spacer()

            HStack(spacing: 6) {
                Circle()
                    .fill(cloudStatusFarbe)
                    .frame(width: 9, height: 9)
                Image(systemName: "cloud.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(cloudStatusFarbe)
            }
            .frame(width: 44, height: 32)
            .background(cloudStatusFarbe.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(.systemBackground))
        .shadow(color: .gray.opacity(0.3), radius: 3, x: 0, y: 2)
    }

    @ViewBuilder
    private func destinationView(for tile: MenuTile) -> some View {
        switch tile {
        case .wareneingang: FahrzeugEingabeView()
        case .warenausgang: WarenausgangView()
        case .bestandsliste: BestandslisteView()
        case .einkaufsliste: AutosArchivView()
        case .einstellungen: EinstellungenView()
        case .hilfe: HilfeView()
        }
    }

    private func legeStandardEinstellungenAn() {
        guard einstellungen.isEmpty else { return }
        modelContext.insert(AppEinstellung())
    }

    private func normalisiereSicherheitsstatusWennMoeglich() {
        guard let s = einstellungen.first else { return }

            // Sitzung validieren: Login-Email ohne passendes Konto → abmelden
            if !s.benutzerEmailLokal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let email = s.benutzerEmailLokal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let adminEmail = s.adminEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let istAdmin = !adminEmail.isEmpty && email == adminEmail
                let istMitarbeiter = benutzerKonten.contains(where: { $0.istAktiv && $0.email.lowercased() == email })
                if istAdmin || istMitarbeiter {
                    s.geraetFreigeschaltet = true
                } else {
                s.benutzerEmailLokal = ""
                s.geraetFreigeschaltet = false
                s.benutzerRolle = SupabaseBenutzerRollen.verkaeufer.rawValue
                    s.adminModusAktiv = false
            }
        }

        try? modelContext.save()
    }

    private var autoSyncFingerprint: String {
        fahrzeuge.map { fahrzeug in
            let fin = fahrzeug.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines)
            let bilderToken = fahrzeug.bilder
                .sorted(by: { $0.reihenfolge < $1.reihenfolge })
                .map { "\($0.reihenfolge):\($0.bildData.count):\($0.erstelltAm.timeIntervalSince1970)" }
                .joined(separator: ",")
            let dokumenteToken = fahrzeug.dokumente
                .sorted(by: { $0.reihenfolge < $1.reihenfolge })
                .map { "\($0.reihenfolge):\($0.typ):\($0.dateiname):\($0.dokumentData.count):\($0.erstelltAm.timeIntervalSince1970)" }
                .joined(separator: ",")

            return [
                fin,
                "\(fahrzeug.fahrzeugNummer)",
                fahrzeug.marke,
                fahrzeug.modell,
                "\(fahrzeug.einkaufspreis)",
                "\(fahrzeug.verkaufspreis ?? 0)",
                "\(fahrzeug.verkauft)",
                "\(fahrzeug.istReserviert)",
                "\(fahrzeug.istArchiviert)",
                fahrzeug.notiz,
                "B[\(bilderToken)]",
                "D[\(dokumenteToken)]",
            ].joined(separator: "#")
        }
        .sorted()
        .joined(separator: "||")
    }

    private func starteAutoSyncWennNoetig(fingerprint: String) {
        guard fingerprint != letzterAutoSyncFingerprint else { return }
        guard !autoSyncLaeuft else { return }
        guard einstellungen.first?.autoSyncAktiv != false else {
            letzterAutoSyncFingerprint = fingerprint
            return
        }
          guard let einstellung = einstellungen.first,
              einstellung.cloudFreigegebenAufDiesemGeraet,
              einstellung.benutzerRolle == SupabaseBenutzerRollen.chef.rawValue else { return }
        guard SupabaseSitzungsspeicher.laden() != nil else { return }

        autoSyncTask?.cancel()
        autoSyncTask = Task {
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await fuehreAutoSyncImHintergrundAus(fingerprint: fingerprint)
        }
    }

    @MainActor
    private func fuehreAutoSyncImHintergrundAus(fingerprint: String) async {
        guard !autoSyncLaeuft else { return }
        autoSyncLaeuft = true
        defer { autoSyncLaeuft = false }

        do {
            let accessToken = try await SupabaseSitzungsspeicher.gueltigesAccessToken()
            let syncFaehigeFahrzeuge = fahrzeuge.filter { !$0.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            _ = try await SupabaseFahrzeugSyncClient.speichereAlleBereiche(syncFaehigeFahrzeuge, accessToken: accessToken)
            try await synchronisiereMedienFuerAutoSync(fahrzeuge: syncFaehigeFahrzeuge, accessToken: accessToken)
            SupabaseSyncAutomat.markiereSyncAlsDone()
            letzterAutoSyncFingerprint = fingerprint
        } catch {
            // Fehler werden absichtlich still behandelt, damit lokales Speichern nie blockiert wird.
        }
    }

    private func synchronisiereMedienFuerAutoSync(fahrzeuge: [Fahrzeug], accessToken: String) async throws {
        for fahrzeug in fahrzeuge {
            let fin = fahrzeug.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fin.isEmpty else { continue }

            let erwartetePfade = erwarteteCloudMedienPfadeFuerAutoSync(for: fahrzeug)
            let cloudPfade = Set(try await SupabaseStorageClient.listeDateien(fahrzeugFIN: fin, accessToken: accessToken))
            let zuLoeschendePfade = cloudPfade.subtracting(erwartetePfade)
            for pfad in zuLoeschendePfade {
                try await SupabaseStorageClient.loescheDatei(pfad: pfad, accessToken: accessToken)
            }

            for bild in fahrzeug.bilder.sorted(by: { $0.reihenfolge < $1.reihenfolge }) {
                let pfad = "\(fin)/image/img_\(bild.reihenfolge).jpg"
                try await SupabaseStorageClient.uploadDatei(
                    pfad: pfad,
                    daten: bild.bildData,
                    contentType: "image/jpeg",
                    accessToken: accessToken
                )
            }

            for dokument in fahrzeug.dokumente.sorted(by: { $0.reihenfolge < $1.reihenfolge }) {
                let safeTyp = dokument.typ.replacingOccurrences(of: " ", with: "_")
                let safeDateiname = dokument.dateiname.replacingOccurrences(of: " ", with: "_")
                let pfad = "\(fin)/pdf/doc_\(dokument.reihenfolge)_\(safeTyp)_\(safeDateiname)"
                let contentType = istPDFDataFuerAutoSync(dokument.dokumentData) ? "application/pdf" : "image/jpeg"
                try await SupabaseStorageClient.uploadDatei(
                    pfad: pfad,
                    daten: dokument.dokumentData,
                    contentType: contentType,
                    accessToken: accessToken
                )
            }
        }
    }

    private func istPDFDataFuerAutoSync(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data[0] == 0x25 && data[1] == 0x50 && data[2] == 0x44 && data[3] == 0x46
    }

    private func erwarteteCloudMedienPfadeFuerAutoSync(for fahrzeug: Fahrzeug) -> Set<String> {
        let fin = fahrzeug.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fin.isEmpty else { return [] }

        var pfade = Set<String>()
        for bild in fahrzeug.bilder.sorted(by: { $0.reihenfolge < $1.reihenfolge }) {
            pfade.insert("\(fin)/image/img_\(bild.reihenfolge).jpg")
        }

        for dokument in fahrzeug.dokumente.sorted(by: { $0.reihenfolge < $1.reihenfolge }) {
            let safeTyp = dokument.typ.replacingOccurrences(of: " ", with: "_")
            let safeDateiname = dokument.dateiname.replacingOccurrences(of: " ", with: "_")
            pfade.insert("\(fin)/pdf/doc_\(dokument.reihenfolge)_\(safeTyp)_\(safeDateiname)")
        }

        return pfade
    }
}

struct NochNichtAngemeldetView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                EinstellungenHeroCard(
                    title: "Willkommen",
                    subtitle: "Melde dich an, um die App zu nutzen.",
                    systemImage: "lock.shield.fill",
                    gradientColors: [AppTheme.primaryBlue, AppTheme.accentTeal]
                )
                .padding(.horizontal)

                VStack(spacing: 12) {
                    NavigationLink(destination: ZugangsverwaltungView()) {
                        HStack {
                            Spacer()
                            Label("Admin-Zentrum", systemImage: "crown.fill")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                        .padding(.vertical, 16)
                        .background(LinearGradient(colors: [AppTheme.primaryRed, AppTheme.accentAmber], startPoint: .leading, endPoint: .trailing))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    NavigationLink(destination: MitarbeiterAnmeldungView()) {
                        HStack {
                            Spacer()
                            Label("Mitarbeiter-Anmeldung", systemImage: "person.badge.key.fill")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                        .padding(.vertical, 16)
                        .background(LinearGradient(colors: [AppTheme.primaryBlue, AppTheme.accentTeal], startPoint: .leading, endPoint: .trailing))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
                .padding(.horizontal)

                EinstellungenInfoLeiste(
                    text: "Admin: Mitarbeiter anlegen und Freigaben vergeben.\nMitarbeiter: Mit E-Mail und Freigabecode separat anmelden.",
                    tint: AppTheme.accentTeal
                )
                .padding(.horizontal)
            }
            .padding(.vertical)
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationTitle("Auto Assistenz 2.0")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ZugangsverwaltungView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var openURL
    @Query private var einstellungen: [AppEinstellung]
    @Query private var benutzer: [AppBenutzer]
    private var s: AppEinstellung? { einstellungen.first }

    @State private var setupEmail = ""
    @State private var setupPin = ""
    @State private var setupPinWdh = ""
    @State private var loginPin = ""
    @State private var neueEmail = ""
    @State private var neueRolle = SupabaseBenutzerRollen.verkaeufer.rawValue
    @State private var resetPin = ""
    @State private var freigabenEditorKonto: AppBenutzer?
    @State private var cloudSyncLaeuftEmail = ""
    @State private var statusText = ""
    @State private var statusFarbe: Color = .secondary

    private var adminNichtEingerichtet: Bool {
        s?.adminPin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
    }

    private var adminAngemeldet: Bool { s?.adminModusAktiv == true }

    private var jemandAngemeldet: Bool {
        !(s?.benutzerEmailLokal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var setupGueltig: Bool {
        setupEmail.contains("@") && setupPin.count >= 4 && setupPin == setupPinWdh
    }

    private var cloudSitzungVorhanden: Bool {
        SupabaseSitzungsspeicher.hatGueltigeSitzung()
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                EinstellungenHeroCard(
                    title: "Zugangsverwaltung",
                    subtitle: "Admin einrichten, Mitarbeiter freigeben, anmelden.",
                    systemImage: "person.2.badge.key.fill",
                    gradientColors: [AppTheme.primaryRed, AppTheme.accentAmber]
                )

                if let s, jemandAngemeldet || adminAngemeldet {
                    aktiveSitzungKarte(s: s)
                }

                if adminNichtEingerichtet {
                    adminEinrichtenKarte()
                } else if adminAngemeldet {
                    if let s { adminVerwaltungKarte(s: s) }
                } else {
                    adminLoginKarte()
                }

                if !statusText.isEmpty {
                    EinstellungenAbschnittKarte(
                        title: "Status",
                        subtitle: "Letzte Aktion",
                        systemImage: "text.bubble.fill",
                        tint: statusFarbe
                    ) {
                        Text(statusText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(statusFarbe)
                    }
                }
            }
            .padding()
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationTitle("Admin-Zentrum")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $freigabenEditorKonto) { konto in
            MitarbeiterFreigabenEditorView(konto: konto)
        }
    }

    @ViewBuilder
    private func aktiveSitzungKarte(s: AppEinstellung) -> some View {
        EinstellungenAbschnittKarte(
            title: "Aktive Sitzung",
            subtitle: adminAngemeldet ? "Admin angemeldet" : "Mitarbeiter angemeldet",
            systemImage: adminAngemeldet ? "crown.fill" : "person.fill.checkmark",
            tint: adminAngemeldet ? AppTheme.primaryRed : AppTheme.accentTeal
        ) {
            VStack(spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.benutzerEmailLokal.isEmpty ? s.adminEmail : s.benutzerEmailLokal)
                            .font(.subheadline.weight(.semibold))
                        if let rolle = SupabaseBenutzerRollen(rawValue: s.benutzerRolle) {
                            Text("Rolle: \(rolle.label)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: adminAngemeldet ? "crown.fill" : "person.circle.fill")
                        .foregroundStyle(adminAngemeldet ? AppTheme.accentAmber : AppTheme.accentTeal)
                        .font(.title3)
                }
                Button {
                    abmelden(s: s)
                } label: {
                    HStack {
                        Spacer()
                        Text(adminAngemeldet ? "Admin abmelden" : "Benutzer abmelden")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .padding(.vertical, 12)
                    .background(Color.orange.opacity(0.12))
                    .foregroundStyle(.orange)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.orange.opacity(0.3), lineWidth: 1))
                }
            }
        }
    }

    @ViewBuilder
    private func adminEinrichtenKarte() -> some View {
        EinstellungenAbschnittKarte(
            title: "Admin einrichten",
            subtitle: "Einmalige Ersteinrichtung dieses Geraets",
            systemImage: "shield.lefthalf.filled.badge.checkmark",
            tint: AppTheme.primaryRed
        ) {
            VStack(spacing: 12) {
                EinstellungenInfoLeiste(
                    text: "Richte einmalig den Admin ein. Danach koennen Mitarbeiter per Code freigeschaltet werden.",
                    tint: AppTheme.accentTeal
                )
                EinstellungenTextfeldKarte(title: "Admin E-Mail", placeholder: "admin@firma.de", text: $setupEmail)
                EinstellungenSecureFieldKarte(title: "Admin PIN (mind. 4 Stellen)", placeholder: "PIN eingeben", text: $setupPin)
                EinstellungenSecureFieldKarte(title: "PIN bestaetigen", placeholder: "PIN wiederholen", text: $setupPinWdh)
                Button {
                    adminEinrichten()
                } label: {
                    HStack {
                        Spacer()
                        Text("Admin jetzt anlegen")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .padding(.vertical, 14)
                    .background(
                        setupGueltig
                            ? LinearGradient(colors: [AppTheme.primaryRed, AppTheme.accentAmber], startPoint: .leading, endPoint: .trailing)
                            : LinearGradient(colors: [Color.gray.opacity(0.35), Color.gray.opacity(0.35)], startPoint: .leading, endPoint: .trailing)
                    )
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .disabled(!setupGueltig)
            }
        }
    }

    @ViewBuilder
    private func adminLoginKarte() -> some View {
        EinstellungenAbschnittKarte(
            title: "Admin-Bereich",
            subtitle: "Mit Admin-PIN anmelden",
            systemImage: "lock.shield.fill",
            tint: AppTheme.primaryRed
        ) {
            VStack(spacing: 12) {
                if let s {
                    HStack {
                        Image(systemName: "person.fill")
                            .foregroundStyle(AppTheme.primaryRed)
                        Text(s.adminEmail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                EinstellungenSecureFieldKarte(title: "Admin PIN", placeholder: "PIN eingeben", text: $loginPin)
                Button {
                    adminAnmelden()
                } label: {
                    HStack {
                        Spacer()
                        Text("Admin anmelden")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .padding(.vertical, 14)
                    .background(LinearGradient(colors: [AppTheme.primaryRed, AppTheme.accentAmber], startPoint: .leading, endPoint: .trailing))
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
    }

    @ViewBuilder
    private func adminVerwaltungKarte(s: AppEinstellung) -> some View {
        EinstellungenAbschnittKarte(
            title: "Cloud-Einstellungen",
            subtitle: "Supabase-Freigabe fuer Mitarbeiter-Codes",
            systemImage: "cloud.fill",
            tint: AppTheme.accentTeal
        ) {
            VStack(spacing: 10) {
                Toggle(
                    "Cloud auf diesem Geraet aktivieren",
                    isOn: Binding(
                        get: { s.cloudFreigegebenAufDiesemGeraet },
                        set: {
                            s.cloudFreigegebenAufDiesemGeraet = $0
                            try? modelContext.save()
                        }
                    )
                )
                .tint(AppTheme.accentTeal)

                HStack(spacing: 8) {
                    Circle()
                        .fill(cloudSitzungVorhanden ? Color.green : Color.red)
                        .frame(width: 8, height: 8)
                    Text(cloudSitzungVorhanden ? "Cloud Login: angemeldet" : "Cloud Login: nicht angemeldet")
                        .font(.caption)
                        .foregroundStyle(cloudSitzungVorhanden ? Color.green : Color.red)
                    Spacer()
                }

                NavigationLink {
                    SupabaseTestLoginView()
                } label: {
                    HStack {
                        Spacer()
                        Label("Cloud Login oeffnen", systemImage: "person.crop.circle.badge.checkmark")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .padding(.vertical, 10)
                    .background(Color.teal.opacity(0.14))
                    .foregroundStyle(AppTheme.accentTeal)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }

        EinstellungenAbschnittKarte(
            title: "Mitarbeiter verwalten",
            subtitle: "Anlegen, Code erzeugen, per Mail senden",
            systemImage: "person.crop.circle.badge.plus",
            tint: AppTheme.primaryBlue
        ) {
            VStack(spacing: 12) {
                EinstellungenTextfeldKarte(title: "E-Mail des Mitarbeiters", placeholder: "mitarbeiter@firma.de", text: $neueEmail)
                EinstellungenPickerKarte(
                    title: "Rolle",
                    tint: AppTheme.primaryBlue,
                    selection: $neueRolle,
                    options: [
                        ("Verkaeufer", SupabaseBenutzerRollen.verkaeufer.rawValue),
                        ("Chef", SupabaseBenutzerRollen.chef.rawValue),
                    ]
                )
                Button {
                    Task { await mitarbeiterSpeichern() }
                } label: {
                    HStack {
                        Spacer()
                        Text("Speichern + Code erzeugen")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .padding(.vertical, 12)
                    .background(LinearGradient(colors: [AppTheme.primaryBlue, AppTheme.accentTeal], startPoint: .leading, endPoint: .trailing))
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                if !benutzer.isEmpty {
                    Divider()
                    ForEach(benutzer.sorted(by: { $0.email < $1.email })) { konto in
                        mitarbeiterZeile(konto: konto)
                    }
                }
            }
        }

        EinstellungenAbschnittKarte(
            title: "Vollstaendiger Reset",
            subtitle: "Nur mit korrekter Admin-PIN",
            systemImage: "exclamationmark.triangle.fill",
            tint: AppTheme.primaryRed
        ) {
            VStack(spacing: 12) {
                EinstellungenInfoLeiste(
                    text: "Dieser Reset loescht alle lokalen Einstellungen und Zugangsdaten unwiderruflich.",
                    tint: .orange
                )
                EinstellungenSecureFieldKarte(title: "Admin-PIN bestaetigen", placeholder: "PIN fuer Reset", text: $resetPin)
                Button(role: .destructive) {
                    fuehreVollresetAus()
                } label: {
                    HStack {
                        Spacer()
                        Text("Alle lokalen Daten loeschen")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .padding(.vertical, 12)
                    .background(Color.red.opacity(0.12))
                    .foregroundStyle(.red)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.red.opacity(0.3), lineWidth: 1))
                }
            }
        }
    }

    @ViewBuilder
    private func mitarbeiterZeile(konto: AppBenutzer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(konto.email)
                        .font(.subheadline.weight(.semibold))
                    Text("Rolle: \(konto.rolle) · \(konto.istAktiv ? "Aktiv" : "Inaktiv")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(konto.cloudSynchronisiert ? "Cloud: synchronisiert" : "Cloud: NICHT synchronisiert")
                        .font(.caption2)
                        .foregroundStyle(konto.cloudSynchronisiert ? AppTheme.accentMint : .red)
                    if !konto.freigabeCode.isEmpty {
                        Text("Code: \(konto.freigabeCode)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(AppTheme.primaryBlue)
                    }
                }
                Spacer()
                Button(role: .destructive) {
                    modelContext.delete(konto)
                    try? modelContext.save()
                    statusText = "Mitarbeiter geloescht."
                    statusFarbe = .orange
                } label: {
                    Image(systemName: "trash")
                }
            }

            if !konto.gewuenschteBereicheCSV.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let gewuenscht = parseFreigabenCSV(konto.gewuenschteBereicheCSV)
                let labels = MitarbeiterFreigabe.allCases
                    .filter { gewuenscht.contains($0.rawValue) }
                    .map(\.titel)
                    .joined(separator: ", ")
                Text("Fehlende Freigaben (Mitarbeiterwunsch): \(labels)")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if !konto.freigabeCode.isEmpty {
                HStack(spacing: 8) {
                    Button {
                        Task { await synchronisiereMitarbeiterInCloud(konto: konto) }
                    } label: {
                        Label(
                            cloudSyncLaeuftEmail.lowercased() == konto.email.lowercased() ? "Cloud sync..." : "Cloud erneut syncen",
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                        .font(.footnote)
                    }
                    .buttonStyle(.bordered)
                    .tint(konto.cloudSynchronisiert ? AppTheme.accentTeal : AppTheme.primaryRed)
                    .disabled(cloudSyncLaeuftEmail.lowercased() == konto.email.lowercased())

                    Button {
                        freigabenEditorKonto = konto
                    } label: {
                        Label("Freigaben", systemImage: "checklist")
                            .font(.footnote)
                    }
                    .buttonStyle(.bordered)
                    .tint(AppTheme.primaryBlue)

                    Button {
                        sendeCodePerMail(konto: konto)
                    } label: {
                        Label("Code per Mail senden", systemImage: "envelope.fill")
                            .font(.footnote)
                    }
                    .buttonStyle(.bordered)
                    .tint(AppTheme.accentTeal)
                }
            }
        }
        .padding(10)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func adminEinrichten() {
        guard let s else { return }
        let email = setupEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard email.contains("@"), setupPin.count >= 4, setupPin == setupPinWdh else {
            statusText = "Bitte gueltige E-Mail und uebereinstimmende PIN (mind. 4 Stellen) eingeben."
            statusFarbe = .red
            return
        }

        s.adminEmail = email
        s.adminPin = setupPin
        s.adminModusAktiv = true
        s.benutzerEmailLokal = email
        s.benutzerRolle = SupabaseBenutzerRollen.chef.rawValue
        s.geraetFreigeschaltet = true
        s.istErststartAbgeschlossen = true
        s.zugangsmodusFestgelegt = true
        s.istAdminGeraet = true
        s.vorAdminBenutzerEmail = ""
        s.vorAdminBenutzerRolle = ""

        if !benutzer.contains(where: { $0.email.lowercased() == email }) {
            let alle = makeFreigabenCSV(Set(MitarbeiterFreigabe.allCases.map(\.rawValue)))
            modelContext.insert(AppBenutzer(email: email, rolle: SupabaseBenutzerRollen.chef.rawValue, freigabeCode: "", erlaubteBereicheCSV: alle, gewuenschteBereicheCSV: "", cloudSynchronisiert: false, istAktiv: true, erstelltAm: .now, zuletztFreigeschaltetAm: .now))
        }

        try? modelContext.save()
        statusText = "Admin erfolgreich eingerichtet und angemeldet."
        statusFarbe = .green
        setupEmail = ""
        setupPin = ""
        setupPinWdh = ""
    }

    private func adminAnmelden() {
        guard let s else { return }
        guard loginPin == s.adminPin, !s.adminPin.isEmpty else {
            statusText = "PIN falsch. Bitte erneut versuchen."
            statusFarbe = .red
            loginPin = ""
            return
        }

        let aktuellerBenutzer = s.benutzerEmailLokal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let adminEmail = s.adminEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let adminWarSchonAktiv = s.adminModusAktiv || (!aktuellerBenutzer.isEmpty && aktuellerBenutzer == adminEmail)

        if !adminWarSchonAktiv,
           !aktuellerBenutzer.isEmpty,
           aktuellerBenutzer != adminEmail {
            s.vorAdminBenutzerEmail = aktuellerBenutzer
            s.vorAdminBenutzerRolle = s.benutzerRolle
        }

        s.adminModusAktiv = true
        s.benutzerEmailLokal = s.adminEmail
        s.benutzerRolle = SupabaseBenutzerRollen.chef.rawValue
        s.geraetFreigeschaltet = true
        try? modelContext.save()

        statusText = "Admin angemeldet."
        statusFarbe = .green
        loginPin = ""

        Task { await synchronisiereMitarbeiterAusCloudNachAdminLogin() }
    }

    private func abmelden(s: AppEinstellung) {
        let rueckkehrEmail = s.vorAdminBenutzerEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rueckkehrRolle = s.vorAdminBenutzerRolle.trimmingCharacters(in: .whitespacesAndNewlines)

        s.adminModusAktiv = false

        if !rueckkehrEmail.isEmpty {
            s.benutzerEmailLokal = rueckkehrEmail
            s.benutzerRolle = rueckkehrRolle.isEmpty ? SupabaseBenutzerRollen.verkaeufer.rawValue : rueckkehrRolle
            s.geraetFreigeschaltet = true
            s.istAdminGeraet = false
            s.vorAdminBenutzerEmail = ""
            s.vorAdminBenutzerRolle = ""
            try? modelContext.save()

            statusText = "Admin abgemeldet. Mitarbeiter \(rueckkehrEmail) ist weiter angemeldet."
            statusFarbe = .green
            return
        }

        s.benutzerEmailLokal = ""
        s.geraetFreigeschaltet = false
        s.benutzerRolle = SupabaseBenutzerRollen.verkaeufer.rawValue
        s.vorAdminBenutzerEmail = ""
        s.vorAdminBenutzerRolle = ""
        try? modelContext.save()

        statusText = "Abgemeldet."
        statusFarbe = .secondary
    }

    @MainActor
    private func mitarbeiterSpeichern() async {
        guard let s, s.adminModusAktiv else {
            statusText = "Bitte zuerst als Admin anmelden."
            statusFarbe = .red
            return
        }

        let email = neueEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard email.contains("@") && email.contains(".") else {
            statusText = "Bitte eine gueltige E-Mail eingeben."
            statusFarbe = .red
            return
        }

        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let code = String((0..<6).compactMap { _ in alphabet.randomElement() })
        let standardFreigabenCSV = makeFreigabenCSV(standardFreigaben(rolle: neueRolle))

        let zielKonto: AppBenutzer
        if let konto = benutzer.first(where: { $0.email.lowercased() == email }) {
            konto.rolle = neueRolle
            konto.freigabeCode = code
            konto.istAktiv = true
            konto.cloudSynchronisiert = false
            if konto.erlaubteBereicheCSV.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                konto.erlaubteBereicheCSV = standardFreigabenCSV
            }
            zielKonto = konto
        } else {
            let neu = AppBenutzer(email: email, rolle: neueRolle, freigabeCode: code, erlaubteBereicheCSV: standardFreigabenCSV, gewuenschteBereicheCSV: "", cloudSynchronisiert: false, istAktiv: true, erstelltAm: .now, zuletztFreigeschaltetAm: nil)
            modelContext.insert(neu)
            zielKonto = neu
        }

        try? modelContext.save()

        guard s.cloudFreigegebenAufDiesemGeraet else {
            statusText = "Mitarbeiter lokal gespeichert. Code: \(code). Cloud-Freigabe ist deaktiviert."
            statusFarbe = .orange
            neueEmail = ""
            return
        }

        do {
            let accessToken = try await SupabaseSitzungsspeicher.gueltigesAccessToken()
            try await SupabaseMitarbeiterFreigabeClient.speichereFreigabe(email: email, rolle: neueRolle, code: code, accessToken: accessToken)
            zielKonto.cloudSynchronisiert = true
            try? modelContext.save()
            statusText = "Cloud-Speicherung erfolgreich. Code \(code) fuer \(email) - jetzt per Mail senden!"
            statusFarbe = .green
        } catch {
            zielKonto.cloudSynchronisiert = false
            try? modelContext.save()
            statusText = "Mitarbeiter lokal gespeichert (Code: \(code)), aber NICHT in Cloud: \(error.localizedDescription)"
            statusFarbe = .red
        }

        neueEmail = ""
    }

    private func sendeCodePerMail(konto: AppBenutzer) {
        let subject = "Freigabecode Auto Assistenz"
        let body = "Hallo,\n\nDein Freigabecode fuer Auto Assistenz:\nCode: \(konto.freigabeCode)\nE-Mail: \(konto.email)\nRolle: \(konto.rolle)\n\nAnleitung:\n1. App installieren\n2. Einstellungen -> Mitarbeiter-Anmeldung\n3. E-Mail und Code eingeben\n\nViele Gruesse"
        let mailto = "mailto:\(konto.email)?subject=\(subject.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")&body=\(body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
        if let url = URL(string: mailto) {
            openURL(url)
        }
    }

    @MainActor
    private func synchronisiereMitarbeiterAusCloudNachAdminLogin() async {
        guard let s, s.adminModusAktiv else { return }
        guard s.cloudFreigegebenAufDiesemGeraet else { return }

        do {
            let accessToken = try await SupabaseSitzungsspeicher.gueltigesAccessToken()
            let cloudKonten = try await SupabaseMitarbeiterFreigabeClient.ladeAlleFreigaben(accessToken: accessToken)

            var aktualisiert = 0
            for cloudKonto in cloudKonten where cloudKonto.ist_aktiv ?? true {
                let email = cloudKonto.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !email.isEmpty else { continue }

                if let lokal = benutzer.first(where: { $0.email.lowercased() == email }) {
                    lokal.rolle = cloudKonto.rolle
                    lokal.freigabeCode = cloudKonto.freigabe_code ?? lokal.freigabeCode
                    lokal.istAktiv = true
                    lokal.cloudSynchronisiert = true
                    if lokal.erlaubteBereicheCSV.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lokal.erlaubteBereicheCSV = makeFreigabenCSV(standardFreigaben(rolle: cloudKonto.rolle))
                    }
                } else {
                    let neu = AppBenutzer(
                        email: email,
                        rolle: cloudKonto.rolle,
                        freigabeCode: cloudKonto.freigabe_code ?? "",
                        erlaubteBereicheCSV: makeFreigabenCSV(standardFreigaben(rolle: cloudKonto.rolle)),
                        gewuenschteBereicheCSV: "",
                        cloudSynchronisiert: true,
                        istAktiv: true,
                        erstelltAm: .now,
                        zuletztFreigeschaltetAm: nil
                    )
                    modelContext.insert(neu)
                    aktualisiert += 1
                }
            }

            try? modelContext.save()
            if aktualisiert > 0 {
                statusText = "Admin angemeldet. \(aktualisiert) Mitarbeiter aus Cloud wiederhergestellt."
                statusFarbe = .green
            }
        } catch {
            // Admin-Login darf nie von Cloud-Problemen blockiert werden.
        }
    }

    @MainActor
    private func synchronisiereMitarbeiterInCloud(konto: AppBenutzer) async {
        guard let s, s.adminModusAktiv else {
            statusText = "Bitte zuerst als Admin anmelden."
            statusFarbe = .red
            return
        }
        guard s.cloudFreigegebenAufDiesemGeraet else {
            statusText = "Cloud ist auf diesem Geraet deaktiviert."
            statusFarbe = .red
            return
        }
        guard !konto.freigabeCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            statusText = "Dieser Mitarbeiter hat noch keinen Freigabecode. Bitte zuerst speichern."
            statusFarbe = .red
            return
        }

        cloudSyncLaeuftEmail = konto.email
        defer { cloudSyncLaeuftEmail = "" }

        do {
            let accessToken = try await SupabaseSitzungsspeicher.gueltigesAccessToken()
            try await SupabaseMitarbeiterFreigabeClient.speichereFreigabe(
                email: konto.email,
                rolle: konto.rolle,
                code: konto.freigabeCode,
                accessToken: accessToken
            )
            konto.cloudSynchronisiert = true
            try? modelContext.save()
            statusText = "Cloud-Sync erfolgreich fuer \(konto.email)."
            statusFarbe = .green
        } catch {
            konto.cloudSynchronisiert = false
            try? modelContext.save()
            statusText = "Cloud-Sync fehlgeschlagen fuer \(konto.email): \(error.localizedDescription)"
            statusFarbe = .red
        }
    }

    private func fuehreVollresetAus() {
        guard let s else { return }
        guard s.adminModusAktiv else {
            statusText = "Bitte zuerst als Admin anmelden."
            statusFarbe = .red
            return
        }
        guard resetPin == s.adminPin, !s.adminPin.isEmpty else {
            statusText = "Reset abgebrochen: PIN falsch."
            statusFarbe = .red
            return
        }

        for konto in benutzer {
            modelContext.delete(konto)
        }

        s.adminModusAktiv = false
        s.adminPin = ""
        s.adminEmail = ""
        s.zugangsmodusFestgelegt = false
        s.istAdminGeraet = false
        s.benutzerRolle = SupabaseBenutzerRollen.verkaeufer.rawValue
        s.benutzerEmailLokal = ""
        s.geraetFreigeschaltet = false
        s.cloudFreigegebenAufDiesemGeraet = false
        s.istErststartAbgeschlossen = false
        s.offenerFreigabeCode = ""
        s.offenerFreigabeEmail = ""
        s.offenerFreigabeRolle = ""

        try? modelContext.save()
        resetPin = ""
        statusText = "Vollreset abgeschlossen. Bitte Admin neu einrichten."
        statusFarbe = .orange
    }
}

struct MitarbeiterAnmeldungView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var einstellungen: [AppEinstellung]
    @Query private var benutzer: [AppBenutzer]
    private var s: AppEinstellung? { einstellungen.first }

    @State private var maEmail = ""
    @State private var maCode = ""
    @State private var maCodeSichtbar = false
    @State private var maLaeuft = false
    @State private var statusText = ""
    @State private var statusFarbe: Color = .secondary

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                EinstellungenHeroCard(
                    title: "Mitarbeiter-Anmeldung",
                    subtitle: "Nur fuer Mitarbeiter mit Freigabecode.",
                    systemImage: "person.badge.shield.checkmark.fill",
                    gradientColors: [AppTheme.primaryBlue, AppTheme.accentTeal]
                )

                EinstellungenAbschnittKarte(
                    title: "Als Mitarbeiter anmelden",
                    subtitle: "Freigabecode vom Admin eingeben",
                    systemImage: "key.fill",
                    tint: AppTheme.primaryBlue
                ) {
                    VStack(spacing: 12) {
                        EinstellungenInfoLeiste(
                            text: "Gib die E-Mail und den Code aus der Admin-Mail ein.",
                            tint: AppTheme.accentTeal
                        )
                        EinstellungenTextfeldKarte(title: "Deine E-Mail", placeholder: "deine@email.de", text: $maEmail)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Freigabecode")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                if maCodeSichtbar {
                                    TextField(
                                        "z. B. 7X4P9K",
                                        text: Binding(
                                            get: { maCode },
                                            set: { neu in
                                                maCode = neu
                                                    .uppercased()
                                                    .replacingOccurrences(of: " ", with: "")
                                            }
                                        )
                                    )
                                    .textInputAutocapitalization(.characters)
                                    .autocorrectionDisabled(true)
                                } else {
                                    SecureField(
                                        "z. B. 7X4P9K",
                                        text: Binding(
                                            get: { maCode },
                                            set: { neu in
                                                maCode = neu
                                                    .uppercased()
                                                    .replacingOccurrences(of: " ", with: "")
                                            }
                                        )
                                    )
                                    .textInputAutocapitalization(.characters)
                                    .autocorrectionDisabled(true)
                                }

                                Button {
                                    maCodeSichtbar.toggle()
                                } label: {
                                    Image(systemName: maCodeSichtbar ? "eye.slash" : "eye")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 32, height: 32)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(12)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(Color.black.opacity(0.06), lineWidth: 1)
                            )
                        }
                        Button {
                            Task { await mitarbeiterAnmelden() }
                        } label: {
                            HStack {
                                Spacer()
                                Text(maLaeuft ? "Pruefe..." : "Jetzt anmelden")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                            .padding(.vertical, 14)
                            .background(
                                maLaeuft || maEmail.isEmpty || maCode.isEmpty
                                    ? LinearGradient(colors: [Color.gray.opacity(0.35), Color.gray.opacity(0.35)], startPoint: .leading, endPoint: .trailing)
                                    : LinearGradient(colors: [AppTheme.primaryBlue, AppTheme.accentTeal], startPoint: .leading, endPoint: .trailing)
                            )
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .disabled(maLaeuft || maEmail.isEmpty || maCode.isEmpty)
                    }
                }

                if !statusText.isEmpty {
                    EinstellungenAbschnittKarte(
                        title: "Status",
                        subtitle: "Letzte Anmeldung",
                        systemImage: "text.bubble.fill",
                        tint: statusFarbe
                    ) {
                        Text(statusText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(statusFarbe)
                    }
                }
            }
            .padding()
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationTitle("Mitarbeiter-Anmeldung")
        .navigationBarTitleDisplayMode(.inline)
    }

    @MainActor
    private func mitarbeiterAnmelden() async {
        let emailNorm = maEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let codeNorm = maCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !emailNorm.isEmpty, !codeNorm.isEmpty else {
            statusText = "Bitte E-Mail und Code eingeben."
            statusFarbe = .red
            return
        }

        maLaeuft = true
        defer { maLaeuft = false }

        if let konto = benutzer.first(where: { $0.email.lowercased() == emailNorm && $0.freigabeCode.uppercased() == codeNorm }) {
            guard let s else { return }
            konto.istAktiv = true
            konto.zuletztFreigeschaltetAm = .now
            s.benutzerEmailLokal = konto.email.lowercased()
            s.benutzerRolle = konto.rolle
            s.geraetFreigeschaltet = true
            s.adminModusAktiv = false
            s.zugangsmodusFestgelegt = true
            s.istAdminGeraet = false
            s.vorAdminBenutzerEmail = ""
            s.vorAdminBenutzerRolle = ""
            try? modelContext.save()

            statusText = "Willkommen! Angemeldet als \(konto.email)."
            statusFarbe = .green
            maEmail = ""
            maCode = ""
            return
        }

        do {
            let freigabe = try await SupabaseMitarbeiterFreigabeClient.validiereFreigabe(email: emailNorm, code: codeNorm)
            let kontoLokal = benutzer.first(where: { $0.email.lowercased() == freigabe.email.lowercased() })
            if let kontoLokal {
                kontoLokal.rolle = freigabe.rolle
                kontoLokal.istAktiv = true
                kontoLokal.zuletztFreigeschaltetAm = .now
                kontoLokal.cloudSynchronisiert = true
                if kontoLokal.erlaubteBereicheCSV.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    kontoLokal.erlaubteBereicheCSV = makeFreigabenCSV(standardFreigaben(rolle: freigabe.rolle))
                }
            } else {
                modelContext.insert(AppBenutzer(
                    email: freigabe.email.lowercased(),
                    rolle: freigabe.rolle,
                    freigabeCode: "",
                    erlaubteBereicheCSV: makeFreigabenCSV(standardFreigaben(rolle: freigabe.rolle)),
                    gewuenschteBereicheCSV: "",
                    cloudSynchronisiert: true,
                    istAktiv: true,
                    erstelltAm: .now,
                    zuletztFreigeschaltetAm: .now
                ))
            }
            guard let s else { return }
            s.benutzerEmailLokal = freigabe.email.lowercased()
            s.benutzerRolle = freigabe.rolle
            s.geraetFreigeschaltet = true
            s.adminModusAktiv = false
            s.zugangsmodusFestgelegt = true
            s.istAdminGeraet = false
            s.vorAdminBenutzerEmail = ""
            s.vorAdminBenutzerRolle = ""
            try? modelContext.save()

            statusText = "Willkommen! Angemeldet als \(freigabe.email)."
            statusFarbe = .green
            maEmail = ""
            maCode = ""
        } catch {
            if error.localizedDescription.localizedCaseInsensitiveContains("Freigabecode ungueltig") {
                statusText = "Anmeldung fehlgeschlagen: Kein passender Cloud-Eintrag gefunden. Bitte im Admin-Bereich den Mitarbeiter erneut speichern, bis 'Cloud-Speicherung erfolgreich' erscheint."
            } else {
                statusText = "Anmeldung fehlgeschlagen: \(error.localizedDescription)"
            }
            statusFarbe = .red
        }
    }
}

struct MitarbeiterFreigabenEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    let konto: AppBenutzer
    @State private var erlaubte: Set<String>

    init(konto: AppBenutzer) {
        self.konto = konto
        let vorhanden = effektiveFreigaben(csv: konto.erlaubteBereicheCSV, rolle: konto.rolle)
        _erlaubte = State(initialValue: vorhanden)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Mitarbeiter") {
                    Text(konto.email)
                    Text("Rolle: \(konto.rolle)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Freigaben") {
                    ForEach(bearbeitbareFreigaben()) { freigabe in
                        Toggle(isOn: binding(for: freigabe.rawValue)) {
                            Text(freigabe.titel)
                        }
                    }
                }
            }
            .navigationTitle("Freigaben bearbeiten")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Speichern") {
                        var zuSpeichern = erlaubte
                        zuSpeichern.insert(freigabenSettingsKonfiguriertToken)
                        konto.erlaubteBereicheCSV = makeFreigabenCSV(zuSpeichern)
                        let gewuenscht = parseFreigabenCSV(konto.gewuenschteBereicheCSV).subtracting(erlaubte)
                        konto.gewuenschteBereicheCSV = makeFreigabenCSV(gewuenscht)
                        try? modelContext.save()
                        dismiss()
                    }
                }
            }
        }
    }

    private func binding(for wert: String) -> Binding<Bool> {
        Binding(
            get: { erlaubte.contains(wert) },
            set: { aktiv in
                if aktiv {
                    erlaubte.insert(wert)
                } else {
                    erlaubte.remove(wert)
                }
            }
        )
    }
}

struct MitarbeiterFreigabenUebersichtView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var openURL
    @Query private var einstellungen: [AppEinstellung]
    @Query private var benutzer: [AppBenutzer]

    @State private var gewuenschte: Set<String> = []
    @State private var statusText = ""
    @State private var statusFarbe: Color = .secondary

    private var s: AppEinstellung? { einstellungen.first }

    private var email: String {
        s?.benutzerEmailLokal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    private var konto: AppBenutzer? {
        benutzer.first(where: { $0.email.lowercased() == email })
    }

    private var erlaubt: Set<String> {
        effektiveFreigaben(
            csv: konto?.erlaubteBereicheCSV ?? "",
            rolle: s?.benutzerRolle ?? SupabaseBenutzerRollen.verkaeufer.rawValue
        )
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                EinstellungenHeroCard(
                    title: "Meine Freigaben",
                    subtitle: "Sieh deine aktiven Rechte und markiere, was dir fehlt.",
                    systemImage: "checkmark.shield",
                    gradientColors: [AppTheme.accentTeal, AppTheme.primaryBlue]
                )

                EinstellungenAbschnittKarte(title: "Aktuelle Rechte", subtitle: "Gruen = freigegeben", systemImage: "checkmark.circle.fill", tint: AppTheme.accentTeal) {
                    VStack(spacing: 10) {
                        ForEach(MitarbeiterFreigabe.allCases) { freigabe in
                            HStack {
                                Image(systemName: erlaubt.contains(freigabe.rawValue) ? "checkmark.circle.fill" : "xmark.circle")
                                    .foregroundStyle(erlaubt.contains(freigabe.rawValue) ? AppTheme.accentMint : .secondary)
                                Text(freigabe.titel)
                                Spacer()
                            }
                        }
                    }
                }

                EinstellungenAbschnittKarte(title: "Was fehlt dir?", subtitle: "Setze Haken bei fehlenden Freigaben", systemImage: "list.bullet.clipboard", tint: AppTheme.primaryRed) {
                    VStack(spacing: 10) {
                        ForEach(MitarbeiterFreigabe.allCases.filter { !$0.istImmerVerfuegbar && !erlaubt.contains($0.rawValue) }) { freigabe in
                            Toggle(isOn: wunschBinding(for: freigabe.rawValue)) {
                                Text(freigabe.titel)
                            }
                            .tint(AppTheme.primaryRed)
                        }

                        if MitarbeiterFreigabe.allCases.filter({ !$0.istImmerVerfuegbar && !erlaubt.contains($0.rawValue) }).isEmpty {
                            Text("Du hast bereits alle Freigaben.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        Button("Wunschliste speichern") {
                            speichereWunschliste()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.primaryRed)

                        if let s, !s.adminEmail.isEmpty, !gewuenschte.isEmpty {
                            Button("Wunschliste an Admin per Mail senden") {
                                sendeWunschlistePerMail(adminEmail: s.adminEmail)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                if !statusText.isEmpty {
                    EinstellungenInfoLeiste(text: statusText, tint: statusFarbe)
                }
            }
            .padding()
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationTitle("Meine Freigaben")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { ladeWunschliste() }
        .onChange(of: email) { _, _ in ladeWunschliste() }
    }

    private func wunschBinding(for wert: String) -> Binding<Bool> {
        Binding(
            get: { gewuenschte.contains(wert) },
            set: { aktiv in
                if aktiv {
                    gewuenschte.insert(wert)
                } else {
                    gewuenschte.remove(wert)
                }
            }
        )
    }

    private func ladeWunschliste() {
        guard let konto else {
            gewuenschte = []
            return
        }
        gewuenschte = parseFreigabenCSV(konto.gewuenschteBereicheCSV)
    }

    private func speichereWunschliste() {
        guard let s else { return }
        let rolle = s.benutzerRolle
        let erlaubtCSV = makeFreigabenCSV(erlaubt)
        let wunschCSV = makeFreigabenCSV(gewuenschte)

        if let konto {
            konto.gewuenschteBereicheCSV = wunschCSV
            if konto.erlaubteBereicheCSV.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                konto.erlaubteBereicheCSV = erlaubtCSV
            }
        } else if !email.isEmpty {
            modelContext.insert(AppBenutzer(
                email: email,
                rolle: rolle,
                freigabeCode: "",
                erlaubteBereicheCSV: erlaubtCSV,
                gewuenschteBereicheCSV: wunschCSV,
                istAktiv: true,
                erstelltAm: .now,
                zuletztFreigeschaltetAm: .now
            ))
        }

        statusText = "Wunschliste gespeichert."
        statusFarbe = AppTheme.accentTeal
    }

    private func sendeWunschlistePerMail(adminEmail: String) {
        let liste = MitarbeiterFreigabe.allCases
            .filter { gewuenschte.contains($0.rawValue) }
            .map(\.titel)
            .joined(separator: "\n- ")
        let body = "Hallo Admin,\n\nich benoetige folgende Freigaben:\n- \(liste)\n\nMitarbeiter: \(email)"
        let subject = "Freigabewunsch Auto Assistenz"
        let mailto = "mailto:\(adminEmail)?subject=\(subject.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")&body=\(body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
        if let url = URL(string: mailto) {
            openURL(url)
        }
    }
}

struct TileView: View {
    let tile: MenuTile

    var iconColor: Color {
        if tile == .bestandsliste { return AppTheme.primaryRed }
        if tile == .einkaufsliste { return AppTheme.primaryBlue }
        return MenuTile.allCases.firstIndex(of: tile)! % 2 == 0 ? AppTheme.primaryBlue : AppTheme.primaryRed
    }

    var textColor: Color {
        if tile == .bestandsliste { return AppTheme.primaryBlue }
        if tile == .einkaufsliste { return AppTheme.primaryRed }
        return MenuTile.allCases.firstIndex(of: tile)! % 2 == 0 ? AppTheme.primaryRed : AppTheme.primaryBlue
    }

    var body: some View {
        GeometryReader { geo in
            VStack {
                Image(systemName: tile.iconName)
                    .font(.system(size: 42))
                    .foregroundColor(.white)
                    .frame(width: min(geo.size.width * 0.5, 80), height: min(geo.size.width * 0.5, 80))
                    .background(RoundedRectangle(cornerRadius: 15).fill(iconColor))
                    .padding(.top, 15)

                Text(tile.rawValue)
                    .font(.headline)
                    .foregroundColor(textColor)
                    .padding(.bottom, 15)
                    .padding(.horizontal, 10)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(Color.white)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black, lineWidth: 1.5))
            .cornerRadius(12)
        }
        .aspectRatio(1.0, contentMode: .fit)
    }
}

struct FahrzeugThumbnailView: View {
    let fahrzeug: Fahrzeug

    var body: some View {
        if let erstesBild = fahrzeug.bilder.sorted(by: { $0.reihenfolge < $1.reihenfolge }).first,
           let image = UIImage(data: erstesBild.bildData) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                Color.blue.opacity(0.12)
                Image(systemName: "car.fill")
                    .font(.title3)
                    .foregroundStyle(AppTheme.primaryBlue)
            }
        }
    }
}

struct FahrzeugEingabeView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query private var einstellungen: [AppEinstellung]
    @Query(sort: \Fahrzeug.erstelltAm, order: .forward) private var alleFahrzeuge: [Fahrzeug]

    let fahrzeug: Fahrzeug?

    @State private var fahrzeugNummer = 0
    @State private var briefNummer = ""
    @State private var marke = ""
    @State private var d1Typ = ""
    @State private var modell = ""
    @State private var hsn = ""
    @State private var tsn = ""
    @State private var baujahr = ""
    @State private var fahrgestellnummer = ""
    @State private var hubraumCCM = ""
    @State private var einkaufspreis = ""
    @State private var verkaufspreis = ""
    @State private var standort = ""
    @State private var farbe = ""
    @State private var kraftstoff = ""
    @State private var kilometerstand = ""
    @State private var vorbesitzer = ""
    @State private var bereifung = ""
    @State private var tuev = ""
    @State private var fahrzeugKategorie = ""
    @State private var karosserieform = ""
    @State private var getriebe = ""
    @State private var leistungPS = ""
    @State private var notiz = ""
    @State private var ausstattungsmerkmale: Set<String> = []
    @State private var unfallStatus = "Unfallfrei"

    @State private var fotoDaten: [Data] = []
    @State private var dokumentDaten: [Data] = []
    @State private var neuesBildKamera: Data?
    @State private var neuesDokumentKamera: Data?
    @State private var neueBilderGalerie: [Data] = []
    @State private var neueDokumenteGalerie: [Data] = []
    @State private var showingCamera = false
    @State private var showingGallery = false
    @State private var showingDokumentCamera = false
    @State private var showingDokumentGallery = false
    @State private var dokumentVorschau: DokumentVorschauEintrag?
    @State private var showingMarkenSuche = false
    @State private var showingBriefScanner = false
    @State private var ocrAktiv = false
    @State private var erkannterBrief: KFZBriefDaten? = nil
    @State private var briefKameraBild: UIImage? = nil
    @State private var briefAusschnittBild: UIImage? = nil
    @State private var showingBriefAusschnitt = false
    @State private var showingScanValidierungsFehler = false
    @State private var scanValidierungsHinweis = ""

    private let maxBilder = 12
    private let maxDokumente = 12

    init(fahrzeug: Fahrzeug? = nil) {
        self.fahrzeug = fahrzeug
    }

    private var aktuelleEinstellung: AppEinstellung? { einstellungen.first }

    private var istGueltig: Bool {
        fahrzeugNummer > 0 &&
        !marke.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !modell.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        parsedBaujahrWert != nil &&
        !fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        Double(einkaufspreis.replacingOccurrences(of: ",", with: ".")) != nil &&
        (verkaufspreis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || Double(verkaufspreis.replacingOccurrences(of: ",", with: ".")) != nil)
    }

    private var verbleibendeBildSlots: Int {
        max(0, maxBilder - fotoDaten.count)
    }

    private var verbleibendeDokumentSlots: Int {
        max(0, maxDokumente - dokumentDaten.count)
    }

    private var verfuegbareNummern: [Int] {
        let belegteNummern = Set(alleFahrzeuge.compactMap { kandidat -> Int? in
            if let fahrzeug, kandidat === fahrzeug {
                return nil
            }
            if kandidat.verkauft && kandidat.istArchiviert {
                return nil
            }
            return (1 ... 99).contains(kandidat.fahrzeugNummer) ? kandidat.fahrzeugNummer : nil
        })

        return (1 ... 99).filter { !belegteNummern.contains($0) }
    }

    private var nummernAuswahl: [Int] {
        let nummern = Set(verfuegbareNummern + (fahrzeugNummer > 0 ? [fahrzeugNummer] : []))
        return nummern.sorted()
    }

    private var aktuelleNummernHinweis: String {
        if fahrzeugNummer > 0 {
            return "Interne Fahrzeugnummer: \(fahrzeugNummer)"
        }
        return "Keine freie Fahrzeugnummer mehr verfuegbar"
    }

    private var abschnittReihenfolge: [FahrzeugEingabeAbschnitt] {
        parseFahrzeugEingabeAbschnittReihenfolgeCSV(
            aktuelleEinstellung?.fahrzeugEingabeAbschnittReihenfolgeCSV ?? ""
        )
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                gruppenHeaderView
                ForEach(abschnittReihenfolge) { abschnitt in
                    eingabemaskeAbschnittView(abschnitt)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(fahrzeug == nil ? "Fahrzeug-Eingabe" : "Fahrzeug bearbeiten")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(fahrzeug == nil ? "Speichern" : "Aktualisieren") {
                    speichereFahrzeug()
                }
                .disabled(!istGueltig)
            }
            ToolbarItem(placement: .cancellationAction) {
                Button("Abbrechen") {
                    dismiss()
                }
            }
        }
        .sheet(isPresented: $showingCamera) {
            NavigationView {
                ImageCaptureView(bildData: $neuesBildKamera)
            }
        }
        .sheet(isPresented: $showingGallery) {
            NavigationView {
                FahrzeugImagePickerView(bildDaten: $neueBilderGalerie, maxSelection: verbleibendeBildSlots)
            }
        }
        .sheet(isPresented: $showingDokumentCamera) {
            NavigationView {
                DokumentenScannerView(pdfData: $neuesDokumentKamera)
            }
        }
        .sheet(isPresented: $showingDokumentGallery) {
            NavigationView {
                FahrzeugImagePickerView(bildDaten: $neueDokumenteGalerie, maxSelection: verbleibendeDokumentSlots)
            }
        }
        .onChange(of: neuesBildKamera) { _, neu in
            if let neu, fotoDaten.count < maxBilder {
                fotoDaten.append(neu)
                neuesBildKamera = nil
            }
        }
        .onChange(of: neueBilderGalerie) { _, neue in
            guard !neue.isEmpty else { return }
            let erlaubteNeue = Array(neue.prefix(verbleibendeBildSlots))
            fotoDaten.append(contentsOf: erlaubteNeue)
            neueBilderGalerie = []
        }
        .onChange(of: neuesDokumentKamera) { _, neu in
            if let neu, dokumentDaten.count < maxDokumente {
                if istPDFData(neu) {
                    dokumentDaten.append(neu)
                } else if let pdfDaten = erzeugeKompaktesPDF(aus: neu) {
                    dokumentDaten.append(pdfDaten)
                }
                neuesDokumentKamera = nil
            }
        }
        .onChange(of: neueDokumenteGalerie) { _, neue in
            guard !neue.isEmpty else { return }
            let erlaubteNeue = Array(neue.prefix(verbleibendeDokumentSlots))
            let neuePDFs = erlaubteNeue.compactMap { erzeugeKompaktesPDF(aus: $0) }
            dokumentDaten.append(contentsOf: neuePDFs)
            neueDokumenteGalerie = []
        }
        .onChange(of: showingGallery) { _, istOffen in
            if !istOffen {
                neueBilderGalerie = []
            }
        }
        .onChange(of: showingDokumentGallery) { _, istOffen in
            if !istOffen {
                neueDokumenteGalerie = []
            }
        }
        .sheet(isPresented: $showingBriefScanner) {
            KFZBriefKameraWrapperView(bild: $briefKameraBild)
        }
        .sheet(isPresented: $showingBriefAusschnitt) {
            if let rohbild = briefAusschnittBild {
                KFZBriefAusschnittView(bild: rohbild) { zugeschnitten in
                    showingBriefAusschnitt = false
                    starteBriefOCR(mit: zugeschnitten)
                } onAbbrechen: {
                    showingBriefAusschnitt = false
                }
            }
        }
        .sheet(item: $dokumentVorschau) { eintrag in
            DokumentVorschauSheet(eintrag: eintrag)
        }
        .sheet(item: $erkannterBrief) { brief in
            KFZOCRErgebnisView(erkannte: brief, onNeuAusschnitt: {
                erkannterBrief = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    if briefAusschnittBild != nil {
                        showingBriefAusschnitt = true
                    } else {
                        showingBriefScanner = true
                    }
                }
            }) { uebernommen in
                wendeOCRDatenAn(uebernommen)
            }
        }
        .overlay {
            if ocrAktiv {
                ZStack {
                    Color.black.opacity(0.35).ignoresSafeArea()
                    VStack(spacing: 14) {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .scaleEffect(1.4)
                        Text("Dokument wird analysiert…")
                            .foregroundColor(.white)
                            .font(.subheadline)
                    }
                    .padding(28)
                    .background(.ultraThinMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }
            }
        }
        .onChange(of: briefKameraBild) { _, neuesBild in
            guard let bild = neuesBild else { return }
            briefKameraBild = nil
            showingBriefScanner = false
            briefAusschnittBild = bild
            showingBriefAusschnitt = true
        }
        .alert("Scan unvollständig", isPresented: $showingScanValidierungsFehler) {
            Button("Erneut scannen") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    showingBriefScanner = true
                }
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text(scanValidierungsHinweis)
        }
        .onAppear(perform: ladeDaten)
    }

    private func starteBriefOCR(mit bild: UIImage) {
        ocrAktiv = true
        Task {
            let ergebnis = await KFZBriefParser.parse(from: bild)
            ocrAktiv = false

            guard istScanFreigegeben(ergebnis) else {
                scanValidierungsHinweis = "Der markierte Bereich enthält nicht genug Pflichtfelder. Erkannt: \(ergebnis.feldAnzahl)/13. Bitte Dokument im Rahmen neu ausrichten, bis die Kernfelder (D.1/D.3/2.1/2.2/FIN/P.1-P.3/Erstzulassung) klar sichtbar sind."
                showingScanValidierungsFehler = true
                return
            }

            briefAusschnittBild = bild
            showingBriefAusschnitt = false
            showingBriefScanner = false
            erkannterBrief = ergebnis
        }
    }

    private func istScanFreigegeben(_ daten: KFZBriefDaten) -> Bool {
        let hatLinkeStammdaten = !daten.marke.isEmpty || !daten.d1Typ.isEmpty
        let hatModellblock = !daten.modell.isEmpty || !daten.hsn.isEmpty || !daten.tsn.isEmpty
        let hatAntrieb = !daten.kraftstoff.isEmpty || !daten.leistungPS.isEmpty
        return !daten.fahrgestellnummer.isEmpty && hatLinkeStammdaten && hatModellblock && (hatAntrieb || !daten.baujahr.isEmpty) && daten.feldAnzahl >= 6
    }

    private var gruppenHeaderView: some View {
        HStack(spacing: 10) {
            Text("🚗")
                .font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text(fahrzeug == nil ? "Fahrzeug anlegen" : "Fahrzeug bearbeiten")
                    .font(.headline)
                    .foregroundColor(.white)
            }
            Spacer()
            Text("\(fotoDaten.count)/\(maxBilder) Fotos")
                .font(.caption)
                .foregroundColor(.white.opacity(0.9))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(AppTheme.primaryBlue)
        .cornerRadius(8)
    }

    private var bildKarte: some View {
        VStack(alignment: .leading, spacing: 12) {
            kartenkopf(icon: "camera.fill", title: "Fahrzeugbilder", farbe: .blue)

            if fotoDaten.isEmpty {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(UIColor.tertiarySystemGroupedBackground))
                    .frame(height: 100)
                    .overlay {
                        VStack(spacing: 6) {
                            Image(systemName: "photo.badge.plus")
                                .font(.system(size: 30))
                                .foregroundColor(.secondary)
                            Text("Noch keine Bilder hinterlegt")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Array(fotoDaten.enumerated()), id: \.offset) { index, data in
                            ZStack(alignment: .topTrailing) {
                                if let image = UIImage(data: data) {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 96, height: 96)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                Button {
                                    fotoDaten.remove(at: index)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.white, .red)
                                        .font(.title3)
                                }
                                .offset(x: 6, y: -6)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            HStack(spacing: 10) {
                Button { showingCamera = true } label: {
                    Label("Kamera", systemImage: "camera.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .disabled(fotoDaten.count >= maxBilder)

                Button { showingGallery = true } label: {
                    Label("Galerie", systemImage: "photo.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.blue)
                .disabled(fotoDaten.count >= maxBilder)
            }
        }
        .kartenStyle()
    }

    private var briefScanButton: some View {
        Button {
            showingBriefScanner = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "doc.viewfinder.fill")
                    .font(.title3)
                    .foregroundColor(.white)
                VStack(alignment: .leading, spacing: 2) {
                    Text("KFZ-Brief / Fahrzeugschein scannen")
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                    Text("Daten automatisch per Kamera & OCR lesen")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.85))
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundColor(.white.opacity(0.7))
            }
            .padding(12)
            .background(Color.teal)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private var dokumenteKarte: some View {
        VStack(alignment: .leading, spacing: 12) {
            kartenkopf(icon: "doc.text.viewfinder", title: "Fahrzeugdokumente", farbe: .indigo)

            if dokumentDaten.isEmpty {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(UIColor.tertiarySystemGroupedBackground))
                    .frame(height: 100)
                    .overlay {
                        VStack(spacing: 6) {
                            Image(systemName: "doc.badge.plus")
                                .font(.system(size: 30))
                                .foregroundColor(.secondary)
                            Text("Noch keine Dokumente hinterlegt")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Array(dokumentDaten.enumerated()), id: \.offset) { index, data in
                            ZStack(alignment: .topTrailing) {
                                Button {
                                    let istPDF = istPDFData(data)
                                    dokumentVorschau = DokumentVorschauEintrag(
                                        data: data,
                                        titel: istPDF ? "Dokument_\(index + 1).pdf" : "Dokument_\(index + 1).jpg",
                                        istPDF: istPDF
                                    )
                                } label: {
                                    Group {
                                        if let image = dokumentVorschaubild(aus: data) {
                                            Image(uiImage: image)
                                                .resizable()
                                                .scaledToFill()
                                        } else {
                                            ZStack {
                                                Color(UIColor.tertiarySystemGroupedBackground)
                                                Image(systemName: "doc.text.fill")
                                                    .font(.title2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .frame(width: 96, height: 96)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    dokumentDaten.remove(at: index)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.white, .red)
                                        .font(.title3)
                                }
                                .offset(x: 6, y: -6)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Text("\(dokumentDaten.count)/\(maxDokumente) Dokumente")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("Beim Import werden Dokumente automatisch als kompaktes PDF gespeichert.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button { showingDokumentCamera = true } label: {
                    Label("Scannen", systemImage: "doc.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
                .disabled(dokumentDaten.count >= maxDokumente)

                Button { showingDokumentGallery = true } label: {
                    Label("Galerie", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.indigo)
                .disabled(dokumentDaten.count >= maxDokumente)
            }
        }
        .kartenStyle()
    }

    private var fahrzeugInfoKarte: some View {
        VStack(alignment: .leading, spacing: 0) {
            kartenkopf(icon: "car.fill", title: "Fahrzeugdaten", farbe: .blue)
                .padding(.bottom, 14)

            VStack(spacing: 12) {
                briefScanButton
                fahrzeugNummernFeld
                markenFeld
                feldZeile(label: "Brief-Nr.", placeholder: "z. B. ES849634", text: $briefNummer)
                    .textInputAutocapitalization(.characters)
                feldZeile(label: "Marke *", placeholder: "z. B. BMW, Mercedes, Audi", text: $marke, fehlt: marke.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .textInputAutocapitalization(.words)
                feldZeile(label: "D.1 Typ", placeholder: "z. B. 451", text: $d1Typ)
                    .textInputAutocapitalization(.characters)
                feldZeile(label: "Modell *", placeholder: "z. B. 320i, GLC 220d", text: $modell, fehlt: modell.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                feldZeile(label: "HSN (2.1)", placeholder: "z. B. 1313", text: $hsn)
                    .textInputAutocapitalization(.characters)
                feldZeile(label: "TSN (2.2)", placeholder: "z. B. EJJ00040", text: $tsn)
                    .textInputAutocapitalization(.characters)
                feldZeile(label: "Baujahr *", placeholder: "z. B. 2019 oder 20.01.2017", text: $baujahr, fehlt: !baujahr.isEmpty && parsedBaujahrWert == nil)
                    .keyboardType(.numbersAndPunctuation)
                feldZeile(label: "Fahrgestellnummer (FIN) *", placeholder: "z. B. WBA3R910X0K800198", text: $fahrgestellnummer, fehlt: fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .textInputAutocapitalization(.characters)
                feldZeile(label: "Hubraum (ccm)", placeholder: "z. B. 999", text: $hubraumCCM)
                    .keyboardType(.numberPad)
                feldZeile(label: "Einkaufspreis (EUR) *", placeholder: "z. B. 12500", text: $einkaufspreis, fehlt: Double(einkaufspreis.replacingOccurrences(of: ",", with: ".")) == nil && !einkaufspreis.isEmpty)
                    .keyboardType(.decimalPad)
                feldZeile(label: "Verkaufspreis (EUR)", placeholder: "z. B. 14990", text: $verkaufspreis)
                    .keyboardType(.decimalPad)
                feldZeile(label: "Standort", placeholder: "z. B. Aussenstellplatz 3", text: $standort)
            }
        }
        .kartenStyle()
    }

    private var fahrzeugNummernFeld: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Fahrzeugnummer 1-99 *")
                .font(.caption)
                .foregroundColor(.secondary)

            Picker("Fahrzeugnummer", selection: $fahrzeugNummer) {
                if fahrzeugNummer == 0 {
                    Text("Keine Nummer verfuegbar").tag(0)
                }
                ForEach(nummernAuswahl, id: \.self) { nummer in
                    Text("Nr. \(nummer)").tag(nummer)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(UIColor.tertiarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Text(aktuelleNummernHinweis)
                .font(.caption2)
                .foregroundColor(fahrzeugNummer > 0 ? .secondary : .red)
        }
    }

    private var markenFeld: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Automarke aus Liste")
                .font(.caption)
                .foregroundColor(.secondary)

            Button {
                showingMarkenSuche = true
            } label: {
                HStack {
                    Text(marke.isEmpty ? "Marke suchen oder unten tippen" : marke)
                        .foregroundColor(marke.isEmpty ? .secondary : .primary)
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(AppTheme.primaryBlue)
                }
                .padding(10)
                .background(Color(UIColor.tertiarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
        }
        .sheet(isPresented: $showingMarkenSuche) {
            NavigationStack {
                MarkenAuswahlView(ausgewaehlteMarke: $marke)
            }
        }
    }

    private var kategorieKarte: some View {
        VStack(alignment: .leading, spacing: 0) {
            kartenkopf(icon: "tag.fill", title: "Kategorie & Typ", farbe: .red)
                .padding(.bottom, 14)

            VStack(spacing: 12) {
                auswahlZeile(label: "Fahrzeugkategorie", auswahl: $fahrzeugKategorie, optionen: FahrzeugOptionen.kategorien)
                auswahlZeile(label: "Karosserieform", auswahl: $karosserieform, optionen: FahrzeugOptionen.karosserieformen)
                auswahlZeile(label: "Getriebe", auswahl: $getriebe, optionen: FahrzeugOptionen.getriebe)
                feldZeile(label: "Leistung (PS)", placeholder: "z. B. 190", text: $leistungPS)
                    .keyboardType(.numberPad)
            }
        }
        .kartenStyle()
    }

    private var fahrzeugDetailKarte: some View {
        VStack(alignment: .leading, spacing: 0) {
            kartenkopf(icon: "dial.medium.fill", title: "Fahrzeugdetails", farbe: .orange)
                .padding(.bottom, 14)

            VStack(spacing: 12) {
                feldZeile(label: "Kilometerstand", placeholder: "z. B. 85000", text: $kilometerstand)
                    .keyboardType(.numberPad)
                kraftstoffAuswahl
                unfallStatusAuswahl
                feldZeile(label: "Farbe", placeholder: "z. B. Schwarz, Silber, Blau", text: $farbe)
                feldZeile(label: "Vorbesitzer", placeholder: "z. B. 1.Hand, 2.Hand", text: $vorbesitzer)
                feldZeile(label: "Bereifung", placeholder: "z. B. 4fach, 8fach", text: $bereifung)
                feldZeile(label: "TUEV", placeholder: "z. B. 07/2026 oder neu", text: $tuev, )
            }
        }
        .kartenStyle()
    }

    private var kraftstoffAuswahl: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Kraftstoff")
                .font(.caption)
                .foregroundColor(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(FahrzeugOptionen.kraftstoffe, id: \.self) { option in
                        Button {
                            kraftstoff = kraftstoff == option ? "" : option
                        } label: {
                            Text(option)
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(kraftstoff == option ? AppTheme.primaryBlue : Color(UIColor.tertiarySystemGroupedBackground))
                                .foregroundColor(kraftstoff == option ? .white : .primary)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var unfallStatusAuswahl: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Unfallstatus")
                .font(.caption)
                .foregroundColor(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    let optionen = ["Unfallfrei", "Reparierter Unfallschaden", "Unrepariertes Unfallfahrzeug", "Totalschaden"]
                    ForEach(optionen, id: \.self) { option in
                        Button {
                            unfallStatus = unfallStatus == option ? "Unfallfrei" : option
                        } label: {
                            Text(option)
                                .font(.caption2)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(unfallStatus == option ? AppTheme.primaryRed : Color(UIColor.tertiarySystemGroupedBackground))
                                .foregroundColor(unfallStatus == option ? .white : .primary)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var ausstattungKarte: some View {
        VStack(alignment: .leading, spacing: 12) {
            kartenkopf(icon: "checklist", title: "Ausstattungsmerkmale", farbe: .green)
            Text("Auswahl aehnlich zu mobile.de")
                .font(.caption)
                .foregroundColor(.secondary)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
                ForEach(FahrzeugOptionen.ausstattungsmerkmale, id: \.self) { merkmal in
                    Button {
                        if ausstattungsmerkmale.contains(merkmal) {
                            ausstattungsmerkmale.remove(merkmal)
                        } else {
                            ausstattungsmerkmale.insert(merkmal)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: ausstattungsmerkmale.contains(merkmal) ? "checkmark.circle.fill" : "circle")
                            Text(merkmal)
                                .font(.caption)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ausstattungsmerkmale.contains(merkmal) ? AppTheme.primaryBlue.opacity(0.12) : Color(UIColor.tertiarySystemGroupedBackground))
                        .foregroundColor(ausstattungsmerkmale.contains(merkmal) ? AppTheme.primaryBlue : .primary)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .kartenStyle()
    }

    private var notizKarte: some View {
        VStack(alignment: .leading, spacing: 12) {
            kartenkopf(icon: "note.text", title: "Notizen", farbe: .purple)

            VStack(alignment: .leading, spacing: 6) {
                Text("Zustand / Bemerkungen")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextEditor(text: $notiz)
                    .frame(minHeight: 90)
                    .padding(8)
                    .background(Color(UIColor.tertiarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .kartenStyle()
    }

    @ViewBuilder
    private func feldZeile(label: String, placeholder: String, text: Binding<String>, fehlt: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)

            TextField(placeholder, text: text)
                .padding(10)
                .background(Color(UIColor.tertiarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(fehlt ? Color.red.opacity(0.7) : Color.clear, lineWidth: 1.5))
        }
    }

    @ViewBuilder
    private func auswahlZeile(label: String, auswahl: Binding<String>, optionen: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)

            Picker(label, selection: auswahl) {
                Text("Bitte waehlen").tag("")
                ForEach(optionen, id: \.self) { option in
                    Text(option).tag(option)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(UIColor.tertiarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private func kartenkopf(icon: String, title: String, farbe: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(farbe)
                .font(.headline)
            Text(title)
                .font(.headline)
            Spacer()
        }
    }

    @ViewBuilder
    private func eingabemaskeAbschnittView(_ abschnitt: FahrzeugEingabeAbschnitt) -> some View {
        switch abschnitt {
        case .bilder:
            bildKarte
        case .dokumente:
            dokumenteKarte
        case .fahrzeugdaten:
            fahrzeugInfoKarte
        case .kategorieTyp:
            kategorieKarte
        case .fahrzeugdetails:
            fahrzeugDetailKarte
        case .ausstattung:
            ausstattungKarte
        case .notizen:
            notizKarte
        }
    }

    private func ladeDaten() {
        guard let fahrzeug else {
            fahrzeugNummer = verfuegbareNummern.first ?? 0
            fahrzeugKategorie = aktuelleEinstellung?.standardKategorie ?? ""
            karosserieform = aktuelleEinstellung?.standardKarosserieform ?? ""
            getriebe = aktuelleEinstellung?.standardGetriebe ?? ""
            return
        }

        fahrzeugNummer = fahrzeug.fahrzeugNummer
        briefNummer = fahrzeug.briefNummer
        marke = fahrzeug.marke
        d1Typ = fahrzeug.d1Typ
        modell = fahrzeug.modell
        hsn = fahrzeug.hsn
        tsn = fahrzeug.tsn
        baujahr = String(fahrzeug.baujahr)
        fahrgestellnummer = fahrzeug.fahrgestellnummer
        hubraumCCM = fahrzeug.hubraumCCM
        einkaufspreis = formatPreis(fahrzeug.einkaufspreis)
        verkaufspreis = fahrzeug.verkaufspreis.map(formatPreis) ?? ""
        standort = fahrzeug.standort
        farbe = fahrzeug.farbe
        kraftstoff = fahrzeug.kraftstoff
        kilometerstand = fahrzeug.kilometerstand > 0 ? String(fahrzeug.kilometerstand) : ""
        vorbesitzer = fahrzeug.vorbesitzer
        bereifung = fahrzeug.bereifung
        tuev = fahrzeug.tuev
        fahrzeugKategorie = fahrzeug.fahrzeugKategorie.isEmpty ? (aktuelleEinstellung?.standardKategorie ?? "") : fahrzeug.fahrzeugKategorie
        karosserieform = fahrzeug.karosserieform.isEmpty ? (aktuelleEinstellung?.standardKarosserieform ?? "") : fahrzeug.karosserieform
        getriebe = fahrzeug.getriebe.isEmpty ? (aktuelleEinstellung?.standardGetriebe ?? "") : fahrzeug.getriebe
        leistungPS = fahrzeug.leistungPS > 0 ? String(fahrzeug.leistungPS) : ""
        notiz = fahrzeug.notiz
        unfallStatus = fahrzeug.unfallStatus ?? "Unfallfrei"
        ausstattungsmerkmale = Set(fahrzeug.ausstattungsmerkmale.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        fotoDaten = fahrzeug.bilder.sorted(by: { $0.reihenfolge < $1.reihenfolge }).map(\.bildData)
        dokumentDaten = fahrzeug.dokumente.sorted(by: { $0.reihenfolge < $1.reihenfolge }).map(\.dokumentData)
    }

    private func speichereFahrzeug() {
        guard let jahr = parsedBaujahrWert,
              let preis = Double(einkaufspreis.replacingOccurrences(of: ",", with: "."))
        else { return }

        let verkaufspreisWert = verkaufspreis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : Double(verkaufspreis.replacingOccurrences(of: ",", with: "."))

        let verwendeterStandort = standort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (aktuelleEinstellung?.standardStandort ?? "Hauptplatz")
            : standort.trimmingCharacters(in: .whitespacesAndNewlines)

        let km = Int(kilometerstand) ?? 0
        let ps = Int(leistungPS) ?? 0
        let ausstattung = ausstattungsmerkmale.sorted().joined(separator: ", ")
        let zielFahrzeug: Fahrzeug
        let istNeuanlage = fahrzeug == nil

        if let fahrzeug {
            zielFahrzeug = fahrzeug
            fahrzeug.fahrzeugNummer = fahrzeugNummer
            fahrzeug.briefNummer = briefNummer.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.marke = marke.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.d1Typ = d1Typ.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.modell = modell.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.hsn = hsn.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.tsn = tsn.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.baujahr = jahr
            fahrzeug.fahrgestellnummer = fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.hubraumCCM = hubraumCCM.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.standort = verwendeterStandort
            fahrzeug.einkaufspreis = preis
            fahrzeug.verkaufspreis = verkaufspreisWert
            fahrzeug.farbe = farbe.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.kraftstoff = kraftstoff
            fahrzeug.kilometerstand = km
            fahrzeug.vorbesitzer = vorbesitzer.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.bereifung = bereifung.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.tuev = tuev.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.notiz = notiz.trimmingCharacters(in: .whitespacesAndNewlines)
            fahrzeug.fahrzeugKategorie = fahrzeugKategorie
            fahrzeug.karosserieform = karosserieform
            fahrzeug.getriebe = getriebe
            fahrzeug.leistungPS = ps
            fahrzeug.ausstattungsmerkmale = ausstattung
            fahrzeug.unfallStatus = unfallStatus
        } else {
            let neuesFahrzeug = Fahrzeug(
                fahrzeugNummer: fahrzeugNummer,
                briefNummer: briefNummer.trimmingCharacters(in: .whitespacesAndNewlines),
                marke: marke.trimmingCharacters(in: .whitespacesAndNewlines),
                d1Typ: d1Typ.trimmingCharacters(in: .whitespacesAndNewlines),
                modell: modell.trimmingCharacters(in: .whitespacesAndNewlines),
                hsn: hsn.trimmingCharacters(in: .whitespacesAndNewlines),
                tsn: tsn.trimmingCharacters(in: .whitespacesAndNewlines),
                baujahr: jahr,
                fahrgestellnummer: fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines),
                hubraumCCM: hubraumCCM.trimmingCharacters(in: .whitespacesAndNewlines),
                standort: verwendeterStandort,
                einkaufspreis: preis,
                verkaufspreis: verkaufspreisWert,
                farbe: farbe.trimmingCharacters(in: .whitespacesAndNewlines),
                kraftstoff: kraftstoff,
                kilometerstand: km,
                vorbesitzer: vorbesitzer.trimmingCharacters(in: .whitespacesAndNewlines),
                bereifung: bereifung.trimmingCharacters(in: .whitespacesAndNewlines),
                tuev: tuev.trimmingCharacters(in: .whitespacesAndNewlines),
                notiz: notiz.trimmingCharacters(in: .whitespacesAndNewlines),
                fahrzeugKategorie: fahrzeugKategorie,
                karosserieform: karosserieform,
                getriebe: getriebe,
                leistungPS: ps,
                ausstattungsmerkmale: ausstattung,
                unfallStatus: unfallStatus
            )
            modelContext.insert(neuesFahrzeug)
            zielFahrzeug = neuesFahrzeug
        }

        for bild in zielFahrzeug.bilder {
            modelContext.delete(bild)
        }
        zielFahrzeug.bilder.removeAll()

        for (index, data) in fotoDaten.prefix(maxBilder).enumerated() {
            let bild = FahrzeugBild(reihenfolge: index, bildData: data, fahrzeug: zielFahrzeug)
            zielFahrzeug.bilder.append(bild)
            modelContext.insert(bild)
        }

        for dokument in zielFahrzeug.dokumente {
            modelContext.delete(dokument)
        }
        zielFahrzeug.dokumente.removeAll()

        for (index, data) in dokumentDaten.prefix(maxDokumente).enumerated() {
            let dokument = FahrzeugDokument(
                reihenfolge: index,
                typ: "PDF",
                dateiname: "Dokument_\(index + 1).pdf",
                dokumentData: data,
                fahrzeug: zielFahrzeug
            )
            zielFahrzeug.dokumente.append(dokument)
            modelContext.insert(dokument)
        }

        if istNeuanlage {
            modelContext.insert(Warenbewegung(
                typ: "Eingang",
                fahrzeugName: "\(zielFahrzeug.marke) \(zielFahrzeug.modell)",
                fahrgestellnummer: zielFahrzeug.fahrgestellnummer,
                notiz: notiz.trimmingCharacters(in: .whitespacesAndNewlines)
            ))
        }

        dismiss()
    }

    private func formatPreis(_ preis: Double) -> String {
        if preis.rounded() == preis { return String(Int(preis)) }
        return String(format: "%.2f", preis).replacingOccurrences(of: ".", with: ",")
    }

    private func erzeugeKompaktesPDF(aus bildDaten: Data) -> Data? {
        guard let bild = UIImage(data: bildDaten) else { return nil }

        let maxKante: CGFloat = 1400
        let faktor = min(1, maxKante / max(bild.size.width, bild.size.height))
        let zielGroesse = CGSize(width: max(1, bild.size.width * faktor), height: max(1, bild.size.height * faktor))

        let renderer = UIGraphicsImageRenderer(size: zielGroesse)
        let skaliert = renderer.image { _ in
            bild.draw(in: CGRect(origin: .zero, size: zielGroesse))
        }

          guard let jpeg = skaliert.jpegData(compressionQuality: 0.30),
              let komprimiert = UIImage(data: jpeg) else { return nil }

        let seite = CGRect(x: 0, y: 0, width: 595, height: 842)
        let inhalt = seite.insetBy(dx: 22, dy: 22)
        let zeichnen = aspectFitRect(for: komprimiert.size, in: inhalt)
        let pdfRenderer = UIGraphicsPDFRenderer(bounds: seite)

        return pdfRenderer.pdfData { context in
            context.beginPage()
            komprimiert.draw(in: zeichnen)
        }
    }

    private func istPDFData(_ daten: Data) -> Bool {
        guard daten.count >= 4 else { return false }
        return Array(daten.prefix(4)) == [0x25, 0x50, 0x44, 0x46] // %PDF
    }

    private func dokumentVorschaubild(aus daten: Data) -> UIImage? {
        if istPDFData(daten) {
            return erstellePDFVorschaubild(aus: daten)
        }
        return UIImage(data: daten)
    }

    private func erstellePDFVorschaubild(aus daten: Data) -> UIImage? {
        guard let dokument = PDFDocument(data: daten),
              let seite = dokument.page(at: 0) else { return nil }

        let zielGroesse = CGSize(width: 192, height: 192)
        let renderer = UIGraphicsImageRenderer(size: zielGroesse)
        return renderer.image { context in
            UIColor.systemBackground.setFill()
            context.fill(CGRect(origin: .zero, size: zielGroesse))

            let seitenRect = seite.bounds(for: .mediaBox)
            let fitRect = aspectFitRect(for: seitenRect.size, in: CGRect(origin: .zero, size: zielGroesse).insetBy(dx: 8, dy: 8))
            let skalaX = fitRect.width / seitenRect.width
            let skalaY = fitRect.height / seitenRect.height

            context.cgContext.saveGState()
            context.cgContext.translateBy(x: fitRect.minX, y: fitRect.maxY)
            context.cgContext.scaleBy(x: skalaX, y: -skalaY)
            seite.draw(with: .mediaBox, to: context.cgContext)
            context.cgContext.restoreGState()
        }
    }

    private func aspectFitRect(for groesse: CGSize, in container: CGRect) -> CGRect {
        guard groesse.width > 0, groesse.height > 0 else { return container }
        let faktor = min(container.width / groesse.width, container.height / groesse.height)
        let breite = groesse.width * faktor
        let hoehe = groesse.height * faktor
        let x = container.midX - breite / 2
        let y = container.midY - hoehe / 2
        return CGRect(x: x, y: y, width: breite, height: hoehe)
    }

    private var parsedBaujahrWert: Int? {
        parseBaujahrEingabe(baujahr)
    }

    private func parseBaujahrEingabe(_ text: String) -> Int? {
        let t = normalisiereBaujahrAnzeige(text)
        guard !t.isEmpty else { return nil }

        if let jahr = Int(t), (1900...2100).contains(jahr) {
            return jahr
        }

        // Robustes Datumsformat: erlaubt beliebige Nicht-Ziffern als Trenner.
        if let regex = try? NSRegularExpression(pattern: #"\b(\d{1,2})\D+(\d{1,2})\D+((?:19|20)\d{2})\b"#),
           let match = regex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
           let dayRange = Range(match.range(at: 1), in: t),
           let monthRange = Range(match.range(at: 2), in: t),
           let yearRange = Range(match.range(at: 3), in: t),
           let tag = Int(t[dayRange]),
           let monat = Int(t[monthRange]),
           let jahr = Int(t[yearRange]),
           (1...31).contains(tag),
           (1...12).contains(monat),
           (1900...2100).contains(jahr) {
            return jahr
        }

        // Fallback: wenn irgendwo ein plausibles Jahr vorkommt, akzeptieren.
        if let regex = try? NSRegularExpression(pattern: #"\b((?:19|20)\d{2})\b"#),
           let match = regex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
           let yearRange = Range(match.range(at: 1), in: t),
           let jahr = Int(t[yearRange]),
           (1900...2100).contains(jahr) {
            return jahr
        }

        // Kurzform wie "19" als 2019 interpretieren.
        if let zweistellig = Int(t), (0...99).contains(zweistellig), t.count <= 2 {
            return 2000 + zweistellig
        }

        return nil
    }

    private func normalisiereBaujahrAnzeige(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // Häufige OCR-Verwechslungen bei Zahlen korrigieren.
        var t = trimmed
            .replacingOccurrences(of: "O", with: "0")
            .replacingOccurrences(of: "o", with: "0")
            .replacingOccurrences(of: "I", with: "1")
            .replacingOccurrences(of: "l", with: "1")

        t = t
            .replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "/", with: ".")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)

        if let regex = try? NSRegularExpression(pattern: #"\b(\d{1,2})\D+(\d{1,2})\D+((?:19|20)\d{2})\b"#),
           let match = regex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
           let dayRange = Range(match.range(at: 1), in: t),
           let monthRange = Range(match.range(at: 2), in: t),
           let yearRange = Range(match.range(at: 3), in: t),
           let tag = Int(t[dayRange]),
           let monat = Int(t[monthRange]),
           let jahr = Int(t[yearRange]),
           (1...31).contains(tag),
           (1...12).contains(monat),
           (1900...2100).contains(jahr) {
            return String(format: "%02d.%02d.%04d", tag, monat, jahr)
        }

        if let jahr = parseBaujahrNurJahr(t) {
            return String(jahr)
        }

        return t
    }

    private func parseBaujahrNurJahr(_ text: String) -> Int? {
        if let j = Int(text), (1900...2100).contains(j) { return j }
        if let regex = try? NSRegularExpression(pattern: #"\b((?:19|20)\d{2})\b"#),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let yearRange = Range(match.range(at: 1), in: text),
           let jahr = Int(text[yearRange]),
           (1900...2100).contains(jahr) {
            return jahr
        }
        return nil
    }

    private func wendeOCRDatenAn(_ daten: KFZBriefDaten) {
        if !daten.briefNummer.isEmpty { briefNummer = daten.briefNummer }
        if !daten.marke.isEmpty { marke = daten.marke }
        if !daten.d1Typ.isEmpty { d1Typ = daten.d1Typ }
        if !daten.modell.isEmpty { modell = daten.modell }
        if !daten.hsn.isEmpty { hsn = daten.hsn }
        if !daten.tsn.isEmpty { tsn = daten.tsn }
        if !daten.karosserieform.isEmpty { karosserieform = daten.karosserieform }
        if !daten.baujahr.isEmpty { baujahr = normalisiereBaujahrAnzeige(daten.baujahr) }
        if !daten.fahrgestellnummer.isEmpty { fahrgestellnummer = daten.fahrgestellnummer }
        if !daten.farbe.isEmpty { farbe = daten.farbe }
        if !daten.hubraumCCM.isEmpty { hubraumCCM = daten.hubraumCCM }
        if !daten.kraftstoff.isEmpty { kraftstoff = daten.kraftstoff }
        if !daten.leistungPS.isEmpty { leistungPS = daten.leistungPS }
    }
}

struct WareneingangView: View {
    @State private var showingEingabemaske = false

    var body: some View {
        List {
            Section {
                Button {
                    showingEingabemaske = true
                } label: {
                    Label("Neue Fahrzeug-Eingabemaske", systemImage: "plus.rectangle.on.rectangle")
                        .font(.headline)
                }
            }
        }
        .navigationTitle("Autos Eingang")
        .sheet(isPresented: $showingEingabemaske) {
            NavigationStack { FahrzeugEingabeView() }
        }
    }
}

struct FahrzeugZeile: View {
    let fahrzeug: Fahrzeug

    var body: some View {
        HStack(spacing: 12) {
            FahrzeugThumbnailView(fahrzeug: fahrzeug)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Nr. \(fahrzeug.fahrzeugNummer) · \(fahrzeug.marke) \(fahrzeug.modell)")
                        .font(.headline)
                    Spacer()
                    Text(fahrzeug.istArchiviert ? "Archiv" : (fahrzeug.verkauft ? "Verkauft" : "Im Bestand"))
                        .font(.caption2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(fahrzeug.istArchiviert ? Color.orange.opacity(0.15) : (fahrzeug.verkauft ? Color.red.opacity(0.15) : Color.green.opacity(0.15)))
                        .foregroundStyle(fahrzeug.istArchiviert ? .orange : (fahrzeug.verkauft ? .red : .green))
                        .clipShape(Capsule())

                    if fahrzeug.istReserviert {
                        Text("Reserviert")
                            .font(.caption2)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.15))
                            .foregroundStyle(AppTheme.primaryBlue)
                            .clipShape(Capsule())
                    }
                }

                Text("FIN: \(fahrzeug.fahrgestellnummer)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    if !fahrzeug.fahrzeugKategorie.isEmpty {
                        Label(fahrzeug.fahrzeugKategorie, systemImage: "tag.fill")
                            .font(.caption2)
                    }
                    if !fahrzeug.farbe.isEmpty {
                        Label(fahrzeug.farbe, systemImage: "paintbrush.fill")
                            .font(.caption2)
                    }
                    if fahrzeug.kilometerstand > 0 {
                        Label("\(fahrzeug.kilometerstand) km", systemImage: "gauge.open.with.lines.needle.33percent.and.arrowtriangle")
                            .font(.caption2)
                    }
                }
                .foregroundStyle(.secondary)

                HStack {
                    Text("EK: \(fahrzeug.einkaufspreis, format: .currency(code: "EUR"))")
                    if let vk = fahrzeug.verkaufspreis {
                        Text("VK: \(vk, format: .currency(code: "EUR"))")
                    }
                    if fahrzeug.leistungPS > 0 {
                        Text("PS: \(fahrzeug.leistungPS)")
                    }
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 2)
    }
}

struct WarenausgangView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Fahrzeug.erstelltAm, order: .reverse) private var fahrzeuge: [Fahrzeug]

    @State private var ausgewaehlteFin = ""
    @State private var verkaufspreis = ""
    @State private var notiz = ""
    @State private var bearbeitungsFahrzeug: Fahrzeug?
    @State private var showingFahrzeugAuswahl = false
    @State private var showingKundenHub = false

    private var verfuegbareFahrzeuge: [Fahrzeug] {
        fahrzeuge.filter { !$0.verkauft && !$0.istArchiviert }
    }

    private var kannAusbuchen: Bool {
        !ausgewaehlteFin.isEmpty && Double(verkaufspreis.replacingOccurrences(of: ",", with: ".")) != nil
    }

    private var ausgewaehltesFahrzeug: Fahrzeug? {
        fahrzeuge.first(where: { $0.fahrgestellnummer == ausgewaehlteFin })
    }

    private var reserviertCount: Int {
        verfuegbareFahrzeuge.filter(\.istReserviert).count
    }

    private var bestandWert: Double {
        verfuegbareFahrzeuge.reduce(0) { $0 + $1.einkaufspreis }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "arrow.right.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(.white)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Autos Ausgang")
                                .font(.title3.bold())
                                .foregroundStyle(.white)
                            Text("Fahrzeug verkaufen oder Kundendaten bearbeiten")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        Spacer()
                    }
                }
                .padding(16)
                .background(
                    LinearGradient(colors: [Color.orange, Color.red.opacity(0.85)], startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .clipShape(RoundedRectangle(cornerRadius: 16))

                HStack(spacing: 10) {
                    ausgangKachel(
                        titel: "Im Bestand",
                        wert: "\(verfuegbareFahrzeuge.count)",
                        untertitel: "fahrbereit",
                        farbe: Color.blue
                    )

                    ausgangKachel(
                        titel: "Reserviert",
                        wert: "\(reserviertCount)",
                        untertitel: "mit Kundendaten",
                        farbe: Color.green
                    )
                }

                ausgangKachel(
                    titel: "Bestandswert",
                    wert: bestandWert.formatted(.currency(code: "EUR")),
                    untertitel: "EK-Summe aktuell",
                    farbe: Color.indigo
                )

                Button {
                    dismissKeyboard()
                    showingKundenHub = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "person.3.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.white)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Kundendaten")
                                .font(.headline)
                                .foregroundStyle(.white)
                            Text("Kontakte verwalten, sortieren und direkt anrufen")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.92))
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .padding(14)
                    .background(
                        LinearGradient(colors: [Color.mint, Color.teal.opacity(0.85)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 10) {
                    Text("Fahrzeug auswaehlen")
                        .font(.headline)

                    if verfuegbareFahrzeuge.isEmpty {
                        Text("Kein Fahrzeug im Bestand.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Button {
                            dismissKeyboard()
                            showingFahrzeugAuswahl = true
                        } label: {
                            HStack {
                                Text(ausgewaehltesFahrzeug.map { "Nr. \($0.fahrzeugNummer) - \($0.marke) \($0.modell)" } ?? "Bitte waehlen")
                                    .foregroundStyle(ausgewaehltesFahrzeug == nil ? .secondary : .primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .background(Color(UIColor.tertiarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                    }

                    if let fahrzeug = ausgewaehltesFahrzeug {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("FIN: \(fahrzeug.fahrgestellnummer)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(fahrzeug.farbe.isEmpty ? "Farbe offen" : fahrzeug.farbe) · \(fahrzeug.kraftstoff.isEmpty ? "Kraftstoff offen" : fahrzeug.kraftstoff)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Button {
                            bearbeitungsFahrzeug = fahrzeug
                        } label: {
                            Label("Fahrzeug und Kundendaten bearbeiten", systemImage: "square.and.pencil")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.primaryBlue)

                        if fahrzeug.istReserviert {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Reservierungsdaten")
                                    .font(.subheadline.weight(.semibold))
                                Text("\(fahrzeug.reservierungAnrede) \(fahrzeug.reservierungVorname) \(fahrzeug.reservierungNachname)".trimmingCharacters(in: .whitespaces))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("\(fahrzeug.reservierungStrasse), \(fahrzeug.reservierungPlz) \(fahrzeug.reservierungOrt)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)

                                if let reservierungKaufpreis = fahrzeug.reservierungKaufpreis {
                                    Button {
                                        verkaufspreis = formatPreis(reservierungKaufpreis)
                                    } label: {
                                        Label("Reservierten Kaufpreis uebernehmen", systemImage: "eurosign.circle")
                                            .font(.caption)
                                    }
                                }
                            }
                            .padding(10)
                            .background(Color.green.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
                .padding(14)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                VStack(alignment: .leading, spacing: 10) {
                    Text("Verkauf buchen")
                        .font(.headline)

                    TextField("Verkaufspreis (EUR)", text: $verkaufspreis)
                        .keyboardType(.decimalPad)
                        .padding(12)
                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    TextField("Notiz (optional)", text: $notiz)
                        .padding(12)
                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    Button(action: bucheWarenausgang) {
                        Label("Autos Ausgang buchen", systemImage: "checkmark.seal.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(!kannAusbuchen)
                }
                .padding(14)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .background(Color(UIColor.systemGroupedBackground))
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle("Autos Ausgang")
        .sheet(item: $bearbeitungsFahrzeug) { fahrzeug in
            AusgangBearbeitungsView(fahrzeug: fahrzeug)
        }
        .sheet(isPresented: $showingKundenHub) {
            KundenDatenHubView()
        }
        .sheet(isPresented: $showingFahrzeugAuswahl) {
            NavigationStack {
                List {
                    Section {
                        Button("Bitte waehlen") {
                            ausgewaehlteFin = ""
                            showingFahrzeugAuswahl = false
                        }

                        ForEach(verfuegbareFahrzeuge) { fahrzeug in
                            Button {
                                ausgewaehlteFin = fahrzeug.fahrgestellnummer
                                showingFahrzeugAuswahl = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Nr. \(fahrzeug.fahrzeugNummer) - \(fahrzeug.marke) \(fahrzeug.modell)")
                                        Text("FIN: \(fahrzeug.fahrgestellnummer)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if ausgewaehlteFin == fahrzeug.fahrgestellnummer {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(AppTheme.primaryBlue)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .navigationTitle("Fahrzeug waehlen")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Schliessen") {
                            showingFahrzeugAuswahl = false
                        }
                    }
                }
            }
        }
    }

    private func ausgangKachel(titel: String, wert: String, untertitel: String, farbe: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(titel)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.95))
            Text(wert)
                .font(.title3.bold())
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(untertitel)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.85))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            LinearGradient(colors: [farbe, farbe.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func bucheWarenausgang() {
        guard let preis = Double(verkaufspreis.replacingOccurrences(of: ",", with: ".")),
              let fahrzeug = fahrzeuge.first(where: { $0.fahrgestellnummer == ausgewaehlteFin })
        else { return }

        fahrzeug.verkauft = true
        fahrzeug.verkaufsdatum = .now
        fahrzeug.verkaufspreis = preis
        fahrzeug.istReserviert = false

        modelContext.insert(Warenbewegung(
            typ: "Ausgang",
            fahrzeugName: "\(fahrzeug.marke) \(fahrzeug.modell)",
            fahrgestellnummer: fahrzeug.fahrgestellnummer,
            notiz: notiz.trimmingCharacters(in: .whitespacesAndNewlines)
        ))

        ausgewaehlteFin = ""
        verkaufspreis = ""
        notiz = ""
    }

    private func formatPreis(_ preis: Double) -> String {
        if preis.rounded() == preis { return String(Int(preis)) }
        return String(format: "%.2f", preis).replacingOccurrences(of: ".", with: ",")
    }
}

struct AusgangBearbeitungsView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var fahrzeug: Fahrzeug

    var body: some View {
        NavigationStack {
            TabView {
                FahrzeugEingabeView(fahrzeug: fahrzeug)
                    .tabItem {
                        Label("Fahrzeug", systemImage: "car.fill")
                    }

                KundenAusgangView(fahrzeug: fahrzeug)
                    .tabItem {
                        Label("Kundendaten", systemImage: "person.text.rectangle")
                    }
            }
            .navigationTitle("Nr. \(fahrzeug.fahrzeugNummer)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Schliessen") { dismiss() }
                }
            }
        }
    }
}

struct KundenAusgangView: View {
    @Environment(\.modelContext) private var modelContext
    @Bindable var fahrzeug: Fahrzeug

    @State private var kundenDokumente: [Data] = []
    @State private var neuesDokumentKamera: Data?
    @State private var neueDokumenteGalerie: [Data] = []
    @State private var showingDokumentCamera = false
    @State private var showingDokumentGallery = false
    @State private var dokumentVorschau: DokumentVorschauEintrag?

    private let maxKundenDokumente = 12

    private var verbleibendeDokumentSlots: Int {
        max(0, maxKundenDokumente - kundenDokumente.count)
    }

    var body: some View {
        Form {
            Section("Kundendaten") {
                Picker("Anrede", selection: $fahrzeug.reservierungAnrede) {
                    Text("Bitte waehlen").tag("")
                    Text("Herr").tag("Herr")
                    Text("Frau").tag("Frau")
                    Text("Divers").tag("Divers")
                    Text("Firma").tag("Firma")
                }

                TextField("Vorname", text: $fahrzeug.reservierungVorname)
                TextField("Nachname / Firma", text: $fahrzeug.reservierungNachname)
                TextField("Strasse und Hausnummer", text: $fahrzeug.reservierungStrasse)
                TextField("PLZ", text: $fahrzeug.reservierungPlz)
                    .keyboardType(.numberPad)
                TextField("Ort", text: $fahrzeug.reservierungOrt)
                TextField("Telefon", text: $fahrzeug.reservierungTelefon)
                    .keyboardType(.phonePad)
                TextField("E-Mail", text: $fahrzeug.reservierungEmail)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                DatePicker("Geburtsdatum", selection: Binding(get: {
                    fahrzeug.reservierungGeburtsdatum ?? Date.now
                }, set: {
                    fahrzeug.reservierungGeburtsdatum = $0
                }), displayedComponents: .date)
                TextField("Ausweisnummer", text: $fahrzeug.reservierungAusweisnummer)
            }

            Section("Vertragsdaten") {
                TextField("Reservierter Kaufpreis (EUR)", text: Binding(get: {
                    fahrzeug.reservierungKaufpreis.map { formatPreis($0) } ?? ""
                }, set: { neuerWert in
                    fahrzeug.reservierungKaufpreis = neuerWert.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? nil
                        : Double(neuerWert.replacingOccurrences(of: ",", with: "."))
                }))
                .keyboardType(.decimalPad)

                TextField("Notiz / Vereinbarung", text: $fahrzeug.reservierungNotiz, axis: .vertical)
                    .lineLimit(3, reservesSpace: true)

                Toggle("Fahrzeug als reserviert markieren", isOn: $fahrzeug.istReserviert)
            }

            Section("Kundendokumente") {
                Text("\(kundenDokumente.count)/\(maxKundenDokumente) Dokumente")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Button {
                        dismissKeyboard()
                        showingDokumentCamera = true
                    } label: {
                        Label("Scannen", systemImage: "doc.viewfinder")
                    }
                    .disabled(kundenDokumente.count >= maxKundenDokumente)

                    Spacer()

                    Button {
                        dismissKeyboard()
                        showingDokumentGallery = true
                    } label: {
                        Label("Galerie", systemImage: "photo.on.rectangle")
                    }
                    .disabled(kundenDokumente.count >= maxKundenDokumente)
                }

                ForEach(Array(kundenDokumente.enumerated()), id: \.offset) { index, data in
                    HStack {
                        Button {
                            let istPDF = istPDFData(data)
                            dokumentVorschau = DokumentVorschauEintrag(
                                data: data,
                                titel: istPDF ? "Kunden_Dokument_\(index + 1).pdf" : "Kunden_Dokument_\(index + 1).jpg",
                                istPDF: istPDF
                            )
                        } label: {
                            Text("Kunden-Dokument \(index + 1)")
                        }

                        Spacer()

                        Button(role: .destructive) {
                            kundenDokumente.remove(at: index)
                        } label: {
                            Image(systemName: "trash")
                        }
                    }
                }
            }
        }
        .navigationTitle("Kundendaten")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.immediately)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Speichern") {
                    dismissKeyboard()
                    speichereKundenDokumente()
                    fahrzeug.reserviertAm = fahrzeug.istReserviert ? (fahrzeug.reserviertAm ?? .now) : nil
                }
            }
        }
        .onAppear {
            ladeKundenDokumente()
            if fahrzeug.istReserviert, fahrzeug.reserviertAm == nil {
                fahrzeug.reserviertAm = .now
            }
        }
        .sheet(isPresented: $showingDokumentCamera) {
            NavigationView {
                DokumentenScannerView(pdfData: $neuesDokumentKamera)
            }
        }
        .sheet(isPresented: $showingDokumentGallery) {
            NavigationView {
                FahrzeugImagePickerView(bildDaten: $neueDokumenteGalerie, maxSelection: verbleibendeDokumentSlots)
            }
        }
        .onChange(of: neuesDokumentKamera) { _, neu in
            guard let neu, kundenDokumente.count < maxKundenDokumente else { return }
            if istPDFData(neu) {
                kundenDokumente.append(neu)
            } else if let pdfDaten = erzeugeKompaktesPDF(aus: neu) {
                kundenDokumente.append(pdfDaten)
            }
            neuesDokumentKamera = nil
        }
        .onChange(of: neueDokumenteGalerie) { _, neue in
            guard !neue.isEmpty else { return }
            let erlaubteNeue = Array(neue.prefix(verbleibendeDokumentSlots))
            let neuePDFs = erlaubteNeue.compactMap { erzeugeKompaktesPDF(aus: $0) }
            kundenDokumente.append(contentsOf: neuePDFs)
            neueDokumenteGalerie = []
        }
        .sheet(item: $dokumentVorschau) { eintrag in
            DokumentVorschauSheet(eintrag: eintrag)
        }
    }

    private func ladeKundenDokumente() {
        kundenDokumente = fahrzeug.dokumente
            .filter { $0.typ == "Kunde" }
            .sorted(by: { $0.reihenfolge < $1.reihenfolge })
            .map(\.dokumentData)
    }

    private func speichereKundenDokumente() {
        let alteKundenDokumente = fahrzeug.dokumente.filter { $0.typ == "Kunde" }
        for dokument in alteKundenDokumente {
            modelContext.delete(dokument)
        }
        fahrzeug.dokumente.removeAll { $0.typ == "Kunde" }

        let startIndex = (fahrzeug.dokumente.map(\.reihenfolge).max() ?? -1) + 1
        for (index, data) in kundenDokumente.prefix(maxKundenDokumente).enumerated() {
            let dokument = FahrzeugDokument(
                reihenfolge: startIndex + index,
                typ: "Kunde",
                dateiname: "Kunden_Dokument_\(index + 1).pdf",
                dokumentData: data,
                fahrzeug: fahrzeug
            )
            fahrzeug.dokumente.append(dokument)
            modelContext.insert(dokument)
        }
    }

    private func formatPreis(_ preis: Double) -> String {
        if preis.rounded() == preis { return String(Int(preis)) }
        return String(format: "%.2f", preis).replacingOccurrences(of: ".", with: ",")
    }

    private func istPDFData(_ daten: Data) -> Bool {
        guard daten.count >= 4 else { return false }
        return Array(daten.prefix(4)) == [0x25, 0x50, 0x44, 0x46]
    }

    private func erzeugeKompaktesPDF(aus bildDaten: Data) -> Data? {
        guard let bild = UIImage(data: bildDaten) else { return nil }

        let maxKante: CGFloat = 1400
        let faktor = min(1, maxKante / max(bild.size.width, bild.size.height))
        let zielGroesse = CGSize(width: max(1, bild.size.width * faktor), height: max(1, bild.size.height * faktor))

        let renderer = UIGraphicsImageRenderer(size: zielGroesse)
        let skaliert = renderer.image { _ in
            bild.draw(in: CGRect(origin: .zero, size: zielGroesse))
        }

        guard let jpeg = skaliert.jpegData(compressionQuality: 0.30),
              let komprimiert = UIImage(data: jpeg) else { return nil }

        let seite = CGRect(x: 0, y: 0, width: 595, height: 842)
        let inhalt = seite.insetBy(dx: 22, dy: 22)
        let zeichnen = aspectFitRect(for: komprimiert.size, in: inhalt)
        let pdfRenderer = UIGraphicsPDFRenderer(bounds: seite)

        return pdfRenderer.pdfData { context in
            context.beginPage()
            komprimiert.draw(in: zeichnen)
        }
    }

    private func aspectFitRect(for groesse: CGSize, in container: CGRect) -> CGRect {
        guard groesse.width > 0, groesse.height > 0 else { return container }
        let faktor = min(container.width / groesse.width, container.height / groesse.height)
        let breite = groesse.width * faktor
        let hoehe = groesse.height * faktor
        let x = container.midX - breite / 2
        let y = container.midY - hoehe / 2
        return CGRect(x: x, y: y, width: breite, height: hoehe)
    }
}

struct KundenDatenHubView: View {
    private struct KundenEintrag: Identifiable {
        let id: PersistentIdentifier
        let fahrzeug: Fahrzeug
        let name: String
        let telefon: String
        let letzterKontakt: Date
    }

    private enum KundenSortierung: String, CaseIterable, Identifiable {
        case name = "Name"
        case fahrzeug = "Fahrzeug"
        case letzterKontakt = "Letzter Kontakt"

        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Fahrzeug.erstelltAm, order: .reverse) private var fahrzeuge: [Fahrzeug]

    @State private var sortierung: KundenSortierung = .name
    @State private var showingNeu = false

    private var kundenEintraege: [KundenEintrag] {
        let basis = fahrzeuge
            .filter { !$0.istArchiviert }
            .compactMap { fahrzeug -> KundenEintrag? in
                let name = "\(fahrzeug.reservierungVorname) \(fahrzeug.reservierungNachname)".trimmingCharacters(in: .whitespacesAndNewlines)
                let telefon = fahrzeug.reservierungTelefon.trimmingCharacters(in: .whitespacesAndNewlines)
                let hatDaten = !name.isEmpty || !telefon.isEmpty || !fahrzeug.reservierungEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                guard hatDaten else { return nil }
                return KundenEintrag(
                    id: fahrzeug.persistentModelID,
                    fahrzeug: fahrzeug,
                    name: name.isEmpty ? "Ohne Namen" : name,
                    telefon: telefon,
                    letzterKontakt: fahrzeug.reserviertAm ?? fahrzeug.erstelltAm
                )
            }

        switch sortierung {
        case .name:
            return basis.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .fahrzeug:
            return basis.sorted {
                if $0.fahrzeug.marke != $1.fahrzeug.marke {
                    return $0.fahrzeug.marke.localizedCaseInsensitiveCompare($1.fahrzeug.marke) == .orderedAscending
                }
                if $0.fahrzeug.modell != $1.fahrzeug.modell {
                    return $0.fahrzeug.modell.localizedCaseInsensitiveCompare($1.fahrzeug.modell) == .orderedAscending
                }
                return $0.fahrzeug.fahrzeugNummer < $1.fahrzeug.fahrzeugNummer
            }
        case .letzterKontakt:
            return basis.sorted { $0.letzterKontakt > $1.letzterKontakt }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    Button {
                        dismissKeyboard()
                        showingNeu = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 26))
                                .foregroundStyle(.white)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Kundendaten neu anlegen")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                Text("Neuen Kunden einem Fahrzeug zuordnen")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                            Spacer()
                        }
                        .padding(14)
                        .background(
                            LinearGradient(colors: [Color.blue, Color.cyan.opacity(0.85)], startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)

                    Picker("Sortierung", selection: $sortierung) {
                        ForEach(KundenSortierung.allCases) { eintrag in
                            Text(eintrag.rawValue).tag(eintrag)
                        }
                    }
                    .pickerStyle(.segmented)

                    if kundenEintraege.isEmpty {
                        Text("Noch keine Kundendaten vorhanden.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color(UIColor.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        ForEach(kundenEintraege) { eintrag in
                            NavigationLink {
                                KundenAusgangView(fahrzeug: eintrag.fahrzeug)
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text(eintrag.name)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Text("Nr. \(eintrag.fahrzeug.fahrzeugNummer)")
                                            .font(.caption2)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(Color.teal.opacity(0.15))
                                            .foregroundStyle(.teal)
                                            .clipShape(Capsule())
                                    }

                                    Text("\(eintrag.fahrzeug.marke) \(eintrag.fahrzeug.modell)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)

                                    HStack {
                                        if let url = telefonURL(aus: eintrag.telefon) {
                                            Link(destination: url) {
                                                Label(eintrag.telefon, systemImage: "phone.fill")
                                                    .font(.caption)
                                            }
                                            .buttonStyle(.bordered)
                                        } else {
                                            Label("Keine Telefonnummer", systemImage: "phone.slash")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }

                                        Spacer()

                                        Text("Kontakt: \(eintrag.letzterKontakt.formatted(date: .abbreviated, time: .omitted))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(12)
                                .background(Color(UIColor.secondarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(14)
            }
            .background(Color(UIColor.systemGroupedBackground))
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("Kundendaten")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Schliessen") { dismiss() }
                }
            }
            .sheet(isPresented: $showingNeu) {
                KundenNeuAnlegenView()
            }
        }
    }

    private func telefonURL(aus raw: String) -> URL? {
        let erlaubt = CharacterSet(charactersIn: "+0123456789")
        let bereinigt = String(raw.unicodeScalars.filter { erlaubt.contains($0) })
        guard !bereinigt.isEmpty else { return nil }
        return URL(string: "tel://\(bereinigt)")
    }
}

struct KundenNeuAnlegenView: View {
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Fahrzeug.erstelltAm, order: .reverse) private var fahrzeuge: [Fahrzeug]

    @State private var ausgewaehlteFIN: String = ""
    @State private var anrede: String = ""
    @State private var vorname: String = ""
    @State private var nachname: String = ""
    @State private var strasse: String = ""
    @State private var plz: String = ""
    @State private var ort: String = ""
    @State private var telefon: String = ""
    @State private var email: String = ""

    private var verfuegbareFahrzeuge: [Fahrzeug] {
        fahrzeuge.filter { !$0.istArchiviert }
    }

    private var ausgewaehltesFahrzeug: Fahrzeug? {
        verfuegbareFahrzeuge.first(where: { $0.fahrgestellnummer == ausgewaehlteFIN })
    }

    private var kannSpeichern: Bool {
        ausgewaehltesFahrzeug != nil && !nachname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Fahrzeug") {
                    Picker("Zuordnen", selection: $ausgewaehlteFIN) {
                        Text("Bitte waehlen").tag("")
                        ForEach(verfuegbareFahrzeuge) { fahrzeug in
                            Text("Nr. \(fahrzeug.fahrzeugNummer) - \(fahrzeug.marke) \(fahrzeug.modell)")
                                .tag(fahrzeug.fahrgestellnummer)
                        }
                    }
                }

                Section("Kunde") {
                    Picker("Anrede", selection: $anrede) {
                        Text("Bitte waehlen").tag("")
                        Text("Herr").tag("Herr")
                        Text("Frau").tag("Frau")
                        Text("Divers").tag("Divers")
                        Text("Firma").tag("Firma")
                    }
                    TextField("Vorname", text: $vorname)
                    TextField("Nachname / Firma *", text: $nachname)
                    TextField("Strasse und Hausnummer", text: $strasse)
                    TextField("PLZ", text: $plz)
                        .keyboardType(.numberPad)
                    TextField("Ort", text: $ort)
                    TextField("Telefon", text: $telefon)
                        .keyboardType(.phonePad)
                    TextField("E-Mail", text: $email)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                }
            }
            .navigationTitle("Kundendaten neu")
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.immediately)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Abbrechen") {
                        dismissKeyboard()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Speichern") {
                        dismissKeyboard()
                        guard let fahrzeug = ausgewaehltesFahrzeug else { return }
                        fahrzeug.reservierungAnrede = anrede
                        fahrzeug.reservierungVorname = vorname.trimmingCharacters(in: .whitespacesAndNewlines)
                        fahrzeug.reservierungNachname = nachname.trimmingCharacters(in: .whitespacesAndNewlines)
                        fahrzeug.reservierungStrasse = strasse.trimmingCharacters(in: .whitespacesAndNewlines)
                        fahrzeug.reservierungPlz = plz.trimmingCharacters(in: .whitespacesAndNewlines)
                        fahrzeug.reservierungOrt = ort.trimmingCharacters(in: .whitespacesAndNewlines)
                        fahrzeug.reservierungTelefon = telefon.trimmingCharacters(in: .whitespacesAndNewlines)
                        fahrzeug.reservierungEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
                        fahrzeug.istReserviert = true
                        fahrzeug.reserviertAm = .now
                        dismiss()
                    }
                    .disabled(!kannSpeichern)
                }
            }
        }
    }
}

struct BestandslisteView: View {
    @Query(sort: \Fahrzeug.erstelltAm, order: .reverse) private var fahrzeuge: [Fahrzeug]
    @State private var nurBestandAnzeigen = true
    @State private var reservierungFahrzeug: Fahrzeug?

    private var angezeigteFahrzeuge: [Fahrzeug] {
        nurBestandAnzeigen ? fahrzeuge.filter { !$0.verkauft && !$0.istArchiviert } : fahrzeuge.filter { !$0.istArchiviert }
    }

    private var bestandAnzahl: Int { fahrzeuge.filter { !$0.verkauft && !$0.istArchiviert }.count }
    private var bestandWert: Double { fahrzeuge.filter { !$0.verkauft && !$0.istArchiviert }.reduce(0) { $0 + $1.einkaufspreis } }

    var body: some View {
        List {
            Section {
                Toggle("Nur aktuellen Bestand anzeigen", isOn: $nurBestandAnzeigen)
            }

            Section("Kennzahlen") {
                LabeledContent("Fahrzeuge im Bestand", value: "\(bestandAnzahl)")
                LabeledContent("Einkaufswert", value: bestandWert, format: .currency(code: "EUR"))
            }

            Section("Fahrzeuge (\(angezeigteFahrzeuge.count))") {
                if angezeigteFahrzeuge.isEmpty {
                    Text("Keine Fahrzeuge fuer diesen Filter vorhanden.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(angezeigteFahrzeuge) { fahrzeug in
                        VStack(alignment: .leading, spacing: 10) {
                            NavigationLink {
                                FahrzeugEingabeView(fahrzeug: fahrzeug)
                            } label: {
                                FahrzeugZeile(fahrzeug: fahrzeug)
                            }

                            if !fahrzeug.verkauft {
                                HStack {
                                    Button {
                                        reservierungFahrzeug = fahrzeug
                                    } label: {
                                        Label(fahrzeug.istReserviert ? "Reservierung bearbeiten" : "Reservieren", systemImage: fahrzeug.istReserviert ? "person.text.rectangle.fill" : "person.badge.plus")
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(AppTheme.primaryBlue)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button {
                                fahrzeug.istArchiviert = true
                                fahrzeug.archiviertAm = .now
                                fahrzeug.archivGrund = fahrzeug.verkauft ? "Verkauft" : "Manuell archiviert"
                            } label: {
                                Label("Archivieren", systemImage: "archivebox.fill")
                            }
                            .tint(.orange)
                        }
                    }
                }
            }
        }
        .navigationTitle("Autos Bestand")
        .sheet(item: $reservierungFahrzeug) { fahrzeug in
            NavigationStack {
                ReservierungsFormularView(fahrzeug: fahrzeug)
            }
        }
    }
}

struct MarkenAuswahlView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var ausgewaehlteMarke: String
    @State private var suchtext = ""

    private var gruppierteMarken: [(String, [String])] {
        let basis = FahrzeugOptionen.marken.filter {
            suchtext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.localizedCaseInsensitiveContains(suchtext)
        }.sorted()

        let gruppiert = Dictionary(grouping: basis) { String($0.prefix(1)).uppercased() }
        return gruppiert.keys.sorted().map { ($0, gruppiert[$0] ?? []) }
    }

    var body: some View {
        List {
            ForEach(gruppierteMarken, id: \.0) { buchstabe, marken in
                Section(buchstabe) {
                    ForEach(marken, id: \.self) { marke in
                        Button {
                            ausgewaehlteMarke = marke
                            dismiss()
                        } label: {
                            HStack {
                                Text(marke)
                                Spacer()
                                if ausgewaehlteMarke == marke {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(AppTheme.primaryBlue)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .searchable(text: $suchtext, prompt: "Automarke suchen")
        .navigationTitle("Automarke")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Schliessen") { dismiss() }
            }
        }
    }
}

struct ReservierungsFormularView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var fahrzeug: Fahrzeug

    private var istGueltig: Bool {
        !fahrzeug.istReserviert || (
            !fahrzeug.reservierungNachname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !fahrzeug.reservierungStrasse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !fahrzeug.reservierungPlz.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !fahrzeug.reservierungOrt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
    }

    var body: some View {
        Form {
            Section("Fahrzeug") {
                Text("Nr. \(fahrzeug.fahrzeugNummer) · \(fahrzeug.marke) \(fahrzeug.modell)")
                Text("FIN: \(fahrzeug.fahrgestellnummer)")
                    .foregroundStyle(.secondary)
            }

            Section("Kontaktdaten") {
                Picker("Anrede", selection: $fahrzeug.reservierungAnrede) {
                    Text("Bitte waehlen").tag("")
                    Text("Herr").tag("Herr")
                    Text("Frau").tag("Frau")
                    Text("Divers").tag("Divers")
                    Text("Firma").tag("Firma")
                }
                TextField("Vorname", text: $fahrzeug.reservierungVorname)
                TextField("Nachname / Firma *", text: $fahrzeug.reservierungNachname)
                TextField("Strasse und Hausnummer *", text: $fahrzeug.reservierungStrasse)
                TextField("PLZ *", text: $fahrzeug.reservierungPlz)
                    .keyboardType(.numberPad)
                TextField("Ort *", text: $fahrzeug.reservierungOrt)
                TextField("Telefon", text: $fahrzeug.reservierungTelefon)
                    .keyboardType(.phonePad)
                TextField("E-Mail", text: $fahrzeug.reservierungEmail)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                DatePicker("Geburtsdatum", selection: Binding(get: {
                    fahrzeug.reservierungGeburtsdatum ?? Date.now
                }, set: {
                    fahrzeug.reservierungGeburtsdatum = $0
                }), displayedComponents: .date)
                TextField("Ausweisnummer", text: $fahrzeug.reservierungAusweisnummer)
            }

            Section("Vertragsdaten") {
                TextField("Reservierter Kaufpreis (EUR)", text: Binding(get: {
                    fahrzeug.reservierungKaufpreis.map { formatPreis($0) } ?? ""
                }, set: { neuerWert in
                    fahrzeug.reservierungKaufpreis = neuerWert.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? nil
                        : Double(neuerWert.replacingOccurrences(of: ",", with: "."))
                }))
                .keyboardType(.decimalPad)

                TextField("Notiz / Vereinbarung", text: $fahrzeug.reservierungNotiz, axis: .vertical)
                    .lineLimit(3, reservesSpace: true)
            }

            Section {
                Toggle("Fahrzeug als reserviert markieren", isOn: $fahrzeug.istReserviert)
            }
        }
        .navigationTitle("Reservierung")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Speichern") {
                    fahrzeug.reserviertAm = fahrzeug.istReserviert ? (fahrzeug.reserviertAm ?? .now) : nil
                    if !fahrzeug.istReserviert {
                        leereReservierungsdaten()
                    }
                    dismiss()
                }
                .disabled(!istGueltig)
            }

            ToolbarItem(placement: .cancellationAction) {
                Button("Schliessen") { dismiss() }
            }
        }
        .onAppear {
            if !fahrzeug.istReserviert {
                fahrzeug.istReserviert = true
                fahrzeug.reserviertAm = fahrzeug.reserviertAm ?? .now
            }
        }
    }

    private func leereReservierungsdaten() {
        fahrzeug.reservierungAnrede = ""
        fahrzeug.reservierungVorname = ""
        fahrzeug.reservierungNachname = ""
        fahrzeug.reservierungStrasse = ""
        fahrzeug.reservierungPlz = ""
        fahrzeug.reservierungOrt = ""
        fahrzeug.reservierungTelefon = ""
        fahrzeug.reservierungEmail = ""
        fahrzeug.reservierungGeburtsdatum = nil
        fahrzeug.reservierungAusweisnummer = ""
        fahrzeug.reservierungKaufpreis = nil
        fahrzeug.reservierungNotiz = ""
    }

    private func formatPreis(_ preis: Double) -> String {
        if preis.rounded() == preis { return String(Int(preis)) }
        return String(format: "%.2f", preis).replacingOccurrences(of: ".", with: ",")
    }
}

struct AutosArchivView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Fahrzeug.erstelltAm, order: .reverse) private var fahrzeuge: [Fahrzeug]
    @Query private var einstellungen: [AppEinstellung]

    @State private var suchText = ""
    @State private var adminPinEingabe = ""
    @State private var fahrzeugZumLoeschen: Fahrzeug?
    @State private var showingPinPrompt = false
    @State private var showingPinFehler = false

    private var aktuelleEinstellung: AppEinstellung? { einstellungen.first }

    private var archivFahrzeuge: [Fahrzeug] {
        let basis = fahrzeuge.filter { $0.istArchiviert }
        let query = suchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return basis }
        return basis.filter {
            String($0.fahrzeugNummer).localizedCaseInsensitiveContains(query) ||
            $0.marke.localizedCaseInsensitiveContains(query) ||
            $0.modell.localizedCaseInsensitiveContains(query) ||
            $0.fahrgestellnummer.localizedCaseInsensitiveContains(query) ||
            $0.fahrzeugKategorie.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(AppTheme.primaryBlue)
                    TextField("Archiv durchsuchen", text: $suchText)
                }

                Label(
                    aktuelleEinstellung?.adminModusAktiv == true ? "Admin-Modus aktiv" : "Loeschen nur fuer Admin moeglich",
                    systemImage: aktuelleEinstellung?.adminModusAktiv == true ? "lock.open.fill" : "lock.fill"
                )
                .font(.caption)
                .foregroundStyle(aktuelleEinstellung?.adminModusAktiv == true ? .green : .secondary)
            }

            Section("Archivierte Fahrzeuge (\(archivFahrzeuge.count))") {
                if archivFahrzeuge.isEmpty {
                    Text("Noch keine Fahrzeuge im Archiv.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(archivFahrzeuge) { fahrzeug in
                        NavigationLink {
                            FahrzeugEingabeView(fahrzeug: fahrzeug)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                FahrzeugZeile(fahrzeug: fahrzeug)
                                HStack(spacing: 8) {
                                    Label(fahrzeug.archiviertAm?.formatted(date: .abbreviated, time: .omitted) ?? "Archiviert", systemImage: "archivebox.fill")
                                    if !fahrzeug.archivGrund.isEmpty {
                                        Text(fahrzeug.archivGrund)
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                fahrzeug.istArchiviert = false
                                fahrzeug.archiviertAm = nil
                                fahrzeug.archivGrund = ""
                            } label: {
                                Label("Wiederherstellen", systemImage: "arrow.uturn.backward.circle.fill")
                            }
                            .tint(AppTheme.primaryBlue)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if aktuelleEinstellung?.adminModusAktiv == true {
                                Button(role: .destructive) {
                                    fahrzeugZumLoeschen = fahrzeug
                                    showingPinPrompt = true
                                } label: {
                                    Label("Endgueltig loeschen", systemImage: "trash.fill")
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Autos Archiv")
        .alert("Admin-PIN erforderlich", isPresented: $showingPinPrompt) {
            SecureField("PIN", text: $adminPinEingabe)
            Button("Abbrechen", role: .cancel) {
                adminPinEingabe = ""
                fahrzeugZumLoeschen = nil
            }
            Button("Endgueltig loeschen", role: .destructive) {
                guard adminPinEingabe == aktuelleEinstellung?.adminPin else {
                    showingPinFehler = true
                    return
                }
                if let fahrzeugZumLoeschen {
                    modelContext.delete(fahrzeugZumLoeschen)
                }
                adminPinEingabe = ""
                fahrzeugZumLoeschen = nil
            }
        } message: {
            Text("Archivierte Fahrzeuge duerfen nur vom Admin endgueltig geloescht werden.")
        }
        .alert("PIN falsch", isPresented: $showingPinFehler) {
            Button("OK", role: .cancel) {
                adminPinEingabe = ""
            }
        } message: {
            Text("Die eingegebene Admin-PIN ist nicht korrekt.")
        }
    }
}

struct EinstellungenView: View {
    @Query private var einstellungen: [AppEinstellung]
    @Query private var benutzer: [AppBenutzer]

    struct MenuSection: Identifiable {
        let id = UUID()
        let title: String
        let items: [MenuItem]
    }

    struct MenuItem: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String
        let systemImage: String
        let color: Color
        let destination: AnyView
        let freigabe: MitarbeiterFreigabe
    }

    private var s: AppEinstellung? { einstellungen.first }

    private var gefilterteSections: [MenuSection] {
        guard let s else { return sections }

        if s.benutzerRolle == SupabaseBenutzerRollen.chef.rawValue {
            return sections
        }

        let email = s.benutzerEmailLokal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let konto = benutzer.first(where: { $0.email.lowercased() == email })
        let erlaubte = effektiveFreigaben(csv: konto?.erlaubteBereicheCSV ?? "", rolle: s.benutzerRolle)

        return sections.compactMap { section in
            let items = section.items.filter { $0.freigabe.istImmerVerfuegbar || erlaubte.contains($0.freigabe.rawValue) }
            guard !items.isEmpty else { return nil }
            return MenuSection(title: section.title, items: items)
        }
    }

    private var sections: [MenuSection] {
        [
            MenuSection(title: "App", items: [
                MenuItem(title: "Allgemein", subtitle: "Autohaus, Standort, Sortierung", systemImage: "gear", color: AppTheme.primaryBlue, destination: AnyView(EinstellungenAllgemeinView()), freigabe: .settingsAllgemein),
                MenuItem(title: "Darstellung", subtitle: "Hinweise und Anzeigeoptionen", systemImage: "paintbrush", color: AppTheme.primaryBlue, destination: AnyView(EinstellungenDarstellungView()), freigabe: .settingsDarstellung),
                MenuItem(title: "Eingabemasken", subtitle: "Standardwerte fuer Fahrzeuge", systemImage: "slider.horizontal.3", color: AppTheme.primaryRed, destination: AnyView(FahrzeugMaskenKonfigurationView()), freigabe: .settingsEingabemasken),
            ]),
            MenuSection(title: "Struktur", items: [
                MenuItem(title: "Fahrzeugkategorien", subtitle: "mobile.de-aehnliche Kategorien", systemImage: "tag", color: AppTheme.primaryBlue, destination: AnyView(FahrzeugKategorienView()), freigabe: .settingsFahrzeugkategorien),
                MenuItem(title: "Ausstattung", subtitle: "Merkmalskatalog fuer Fahrzeuge", systemImage: "checklist", color: AppTheme.primaryRed, destination: AnyView(AusstattungsKatalogView()), freigabe: .settingsAusstattung),
            ]),
            MenuSection(title: "Team", items: [
                MenuItem(title: "Admin-Zentrum", subtitle: "Admin-Anmeldung, Mitarbeiter und Freigaben", systemImage: "crown.fill", color: AppTheme.primaryRed, destination: AnyView(ZugangsverwaltungView()), freigabe: .settingsAdminZentrum),
                MenuItem(title: "Mitarbeiter-Anmeldung", subtitle: "Login mit E-Mail und Freigabecode", systemImage: "person.badge.key.fill", color: AppTheme.primaryBlue, destination: AnyView(MitarbeiterAnmeldungView()), freigabe: .settingsMitarbeiterAnmeldung),
                MenuItem(title: "Meine Freigaben", subtitle: "Uebersicht und fehlende Rechte melden", systemImage: "checkmark.shield", color: AppTheme.accentTeal, destination: AnyView(MitarbeiterFreigabenUebersichtView()), freigabe: .settingsMeineFreigaben),
            ]),
            MenuSection(title: "Cloud", items: [
                MenuItem(title: "Cloud Zusammenarbeit", subtitle: "Bestand zwischen Mitarbeitern abgleichen", systemImage: "person.3.sequence.fill", color: AppTheme.accentTeal, destination: AnyView(CloudZusammenarbeitView()), freigabe: .settingsCloudZusammenarbeit),
                MenuItem(title: "Medien-Sync Status", subtitle: "Bilder und Dokumente lokal vs Cloud", systemImage: "photo.on.rectangle.angled", color: AppTheme.accentMint, destination: AnyView(CloudMedienSyncStatusView()), freigabe: .settingsMedienSyncStatus),
            ]),
            MenuSection(title: "Daten", items: [
                MenuItem(title: "Datenmanagement", subtitle: "Archiv und Kennzahlen", systemImage: "archivebox", color: AppTheme.primaryRed, destination: AnyView(EinstellungenDatenmanagementView()), freigabe: .settingsDatenmanagement),
                MenuItem(title: "Ueber", subtitle: "Version und App-Informationen", systemImage: "info.circle", color: AppTheme.primaryBlue, destination: AnyView(EinstellungenUeberView()), freigabe: .settingsUeber),
            ]),
        ]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                EinstellungenHeroCard(
                    title: "Einstellungen",
                    subtitle: "Passe die Fahrzeug-App an deinen Workflow an und behalte Cloud, Sicherheit und Standards im Blick.",
                    systemImage: "slider.horizontal.3",
                    gradientColors: [AppTheme.primaryBlue, AppTheme.accentTeal]
                )
                .padding(.horizontal)

                HStack(spacing: 12) {
                    EinstellungenStatPill(title: "Bereiche", value: "\(gefilterteSections.count)", tint: AppTheme.primaryBlue)
                    EinstellungenStatPill(title: "Cloud", value: "Test aktiv", tint: AppTheme.accentMint)
                    EinstellungenStatPill(title: "Look", value: "Karten", tint: AppTheme.accentAmber)
                }
                .padding(.horizontal)

                ForEach(gefilterteSections) { section in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(section.title)
                                .font(.headline.weight(.bold))
                                .foregroundStyle(AppTheme.darkGray)
                            Spacer()
                            Text("\(section.items.count)")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(section.title == "App" ? AppTheme.primaryBlue : section.title == "Struktur" ? AppTheme.primaryRed : AppTheme.accentTeal)
                                .clipShape(Capsule())
                        }
                        .padding(.horizontal, 4)

                        VStack(spacing: 0) {
                            ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                                NavigationLink(destination: item.destination) {
                                    SettingsNavRow(title: item.title, subtitle: item.subtitle, systemImage: item.systemImage, color: item.color)
                                }
                                .buttonStyle(.plain)

                                if index < section.items.count - 1 {
                                    Divider().padding(.leading, 54)
                                }
                            }
                        }
                        .background(AppTheme.cardSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(Color.white.opacity(0.8), lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(0.06), radius: 14, x: 0, y: 8)
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.vertical, 14)
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SettingsNavRow: View {
    let title: String
    var subtitle: String? = nil
    let systemImage: String
    let color: Color

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                LinearGradient(colors: [color.opacity(0.95), color.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    .frame(width: 42, height: 42)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                Image(systemName: systemImage)
                    .foregroundColor(.white)
                    .font(.system(size: 15, weight: .semibold))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundColor(.primary)
                    .font(.subheadline.weight(.semibold))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(color.opacity(0.8))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
    }
}

struct EinstellungenSeitenHintergrund: View {
    var body: some View {
        LinearGradient(
            colors: [Color(red: 0.95, green: 0.98, blue: 1.0), Color(red: 0.99, green: 0.97, blue: 0.94)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

struct EinstellungenHeroCard: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let gradientColors: [Color]

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.22))
                    .frame(width: 58, height: 58)
                Image(systemName: systemImage)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.9))
            }

            Spacer(minLength: 0)
        }
        .padding(18)
        .background(
            LinearGradient(colors: gradientColors, startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: gradientColors.first?.opacity(0.28) ?? .clear, radius: 18, x: 0, y: 10)
    }
}

struct EinstellungenStatPill: View {
    let title: String
    let value: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.weight(.bold))
                .foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.white.opacity(0.82))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(tint.opacity(0.15), lineWidth: 1)
        )
    }
}

struct EinstellungenAbschnittKarte<Content: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(tint)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline.weight(.bold))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            content
        }
        .padding(16)
        .background(AppTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.9), lineWidth: 1)
        )
        .shadow(color: tint.opacity(0.12), radius: 18, x: 0, y: 10)
    }
}

struct EinstellungenTextfeldKarte: View {
    let title: String
    let placeholder: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .padding(12)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.black.opacity(0.06), lineWidth: 1)
                )
        }
    }
}

struct EinstellungenSecureFieldKarte: View {
    let title: String
    let placeholder: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            SecureField(placeholder, text: $text)
                .padding(12)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.black.opacity(0.06), lineWidth: 1)
                )
        }
    }
}

struct EinstellungenPickerKarte<SelectionValue: Hashable>: View {
    let title: String
    let tint: Color
    @Binding var selection: SelectionValue
    let options: [(label: String, value: SelectionValue)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Picker(title, selection: $selection) {
                ForEach(options, id: \.value) { option in
                    Text(option.label).tag(option.value)
                }
            }
            .pickerStyle(.menu)
            .tint(tint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(tint.opacity(0.18), lineWidth: 1)
            )
        }
    }
}

struct EinstellungenInfoLeiste: View {
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(tint)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct EinstellungenChip: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(tint.opacity(0.1))
            .clipShape(Capsule())
    }
}

struct EinstellungenAllgemeinView: View {
    @Query private var einstellungen: [AppEinstellung]
    private var s: AppEinstellung? { einstellungen.first }

    private func autohausKurzinfo(_ s: AppEinstellung) -> String {
        let ort = [s.autohausPlz, s.autohausOrt]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !ort.isEmpty {
            return ort
        }
        return s.standardStandort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Stammdaten und Logo pflegen" : s.standardStandort
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                EinstellungenHeroCard(
                    title: "Allgemein",
                    subtitle: "Lege Haendlerdaten, Standort und Standards fuer den Alltag fest.",
                    systemImage: "gearshape.2.fill",
                    gradientColors: [AppTheme.primaryBlue, AppTheme.accentTeal]
                )

                if let s {
                    EinstellungenAbschnittKarte(title: "Mein Autohaus", subtitle: "Stammdaten, Recht, Bank und Logo", systemImage: "building.2.fill", tint: AppTheme.primaryBlue) {
                        NavigationLink {
                            MeinAutohausProfilView()
                        } label: {
                            SettingsNavRow(
                                title: s.haendlerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Mein Autohaus bearbeiten" : s.haendlerName,
                                subtitle: autohausKurzinfo(s),
                                systemImage: "building.2.crop.circle.fill",
                                color: AppTheme.primaryBlue
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    EinstellungenAbschnittKarte(title: "Betrieb", subtitle: "Standort fuer neue Fahrzeuge", systemImage: "mappin.and.ellipse", tint: AppTheme.primaryBlue) {
                        EinstellungenTextfeldKarte(title: "Standard-Standort", placeholder: "z. B. Ausstellflaeche", text: Binding(get: { s.standardStandort }, set: { s.standardStandort = $0 }))
                    }

                    EinstellungenAbschnittKarte(title: "Sortierung", subtitle: "Standardansicht fuer deine Listen", systemImage: "arrow.up.arrow.down.circle.fill", tint: AppTheme.accentAmber) {
                        EinstellungenPickerKarte(
                            title: "Standard-Sortierung",
                            tint: AppTheme.accentAmber,
                            selection: Binding(get: { s.standardSortierung }, set: { s.standardSortierung = $0 }),
                            options: [
                                ("Neueste zuerst", "neueste-zuerst"),
                                ("Aelteste zuerst", "aelteste-zuerst"),
                                ("Marke A-Z", "marke-az"),
                            ]
                        )
                    }
                }
            }
            .padding()
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationTitle("Allgemein")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct MeinAutohausProfilView: View {
    @Query private var einstellungen: [AppEinstellung]
    @State private var logoItem: PhotosPickerItem?
    @State private var logoStatusText = ""
    @State private var logoStatusFarbe: Color = .secondary

    private var s: AppEinstellung? { einstellungen.first }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                EinstellungenHeroCard(
                    title: "Mein Autohaus",
                    subtitle: "Pflege alle Stammdaten deines Autohauses fuer spaetere Belege, Drucke und Vorlagen.",
                    systemImage: "building.2.crop.circle.fill",
                    gradientColors: [AppTheme.primaryBlue, AppTheme.accentAmber]
                )

                if let s {
                    EinstellungenAbschnittKarte(title: "Logo", subtitle: "Wird fuer spaetere Anwendungen gespeichert", systemImage: "photo.artframe", tint: AppTheme.accentTeal) {
                        VStack(spacing: 12) {
                            Group {
                                if let data = s.autohausLogoData, let image = UIImage(data: data) {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 150)
                                        .padding(12)
                                        .background(Color.white)
                                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                                .stroke(Color.black.opacity(0.06), lineWidth: 1)
                                        )
                                } else {
                                    VStack(spacing: 8) {
                                        Image(systemName: "photo.badge.plus")
                                            .font(.system(size: 30, weight: .semibold))
                                            .foregroundStyle(AppTheme.accentTeal)
                                        Text("Noch kein Autohaus-Logo gespeichert")
                                            .font(.subheadline.weight(.semibold))
                                        Text("Optimal ist ein quadratisches Logo mit hellem Hintergrund oder transparentem Rand.")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .multilineTextAlignment(.center)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 28)
                                    .padding(.horizontal, 16)
                                    .background(Color.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                                            .stroke(Color.black.opacity(0.06), lineWidth: 1)
                                    )
                                }
                            }

                            PhotosPicker(selection: $logoItem, matching: .images, photoLibrary: .shared()) {
                                HStack {
                                    Spacer()
                                    Label(s.autohausLogoData == nil ? "Logo aus Galerie waehlen" : "Logo ersetzen", systemImage: "photo.on.rectangle")
                                        .fontWeight(.semibold)
                                    Spacer()
                                }
                                .padding(.vertical, 12)
                                .background(LinearGradient(colors: [AppTheme.accentTeal, AppTheme.primaryBlue], startPoint: .leading, endPoint: .trailing))
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            if s.autohausLogoData != nil {
                                Button(role: .destructive) {
                                    s.autohausLogoData = nil
                                    logoStatusText = "Logo entfernt."
                                    logoStatusFarbe = .orange
                                } label: {
                                    HStack {
                                        Spacer()
                                        Label("Logo entfernen", systemImage: "trash")
                                            .fontWeight(.semibold)
                                        Spacer()
                                    }
                                    .padding(.vertical, 12)
                                    .background(Color.red.opacity(0.12))
                                    .foregroundStyle(.red)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.red.opacity(0.28), lineWidth: 1))
                                }
                            }

                            if !logoStatusText.isEmpty {
                                Text(logoStatusText)
                                    .font(.footnote)
                                    .foregroundStyle(logoStatusFarbe)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                    EinstellungenAbschnittKarte(title: "Firmendaten", subtitle: "Basisdaten wie bei einem typischen Autohaus-Impressum", systemImage: "building.columns.fill", tint: AppTheme.primaryBlue) {
                        VStack(spacing: 12) {
                            EinstellungenTextfeldKarte(title: "Firmenname", placeholder: "z. B. Autohaus Becker", text: Binding(get: { s.haendlerName }, set: { s.haendlerName = $0 }))
                            EinstellungenTextfeldKarte(title: "Rechtsform", placeholder: "z. B. GmbH, e.K., OHG", text: Binding(get: { s.autohausRechtsform }, set: { s.autohausRechtsform = $0 }))
                            EinstellungenTextfeldKarte(title: "Inhaber / Geschaeftsfuehrer", placeholder: "Name der verantwortlichen Person", text: Binding(get: { s.autohausLeitung }, set: { s.autohausLeitung = $0 }))
                        }
                    }

                    EinstellungenAbschnittKarte(title: "Anschrift", subtitle: "Firmenanschrift fuer Vorlagen und Belege", systemImage: "mappin.circle.fill", tint: AppTheme.accentAmber) {
                        VStack(spacing: 12) {
                            EinstellungenTextfeldKarte(title: "Strasse und Hausnummer", placeholder: "z. B. Musterstrasse 12", text: Binding(get: { s.autohausStrasse }, set: { s.autohausStrasse = $0 }))
                            EinstellungenTextfeldKarte(title: "PLZ", placeholder: "z. B. 12345", text: Binding(get: { s.autohausPlz }, set: { s.autohausPlz = $0 }))
                            EinstellungenTextfeldKarte(title: "Ort", placeholder: "z. B. Berlin", text: Binding(get: { s.autohausOrt }, set: { s.autohausOrt = $0 }))
                            EinstellungenTextfeldKarte(title: "Land", placeholder: "Deutschland", text: Binding(get: { s.autohausLand }, set: { s.autohausLand = $0 }))
                        }
                    }

                    EinstellungenAbschnittKarte(title: "Kontakt", subtitle: "Oeffentliche Kontaktdaten des Autohauses", systemImage: "phone.circle.fill", tint: AppTheme.accentTeal) {
                        VStack(spacing: 12) {
                            EinstellungenTextfeldKarte(title: "Telefon", placeholder: "z. B. 030 1234567", text: Binding(get: { s.autohausTelefon }, set: { s.autohausTelefon = $0 }))
                            EinstellungenTextfeldKarte(title: "Mobil", placeholder: "z. B. 0171 1234567", text: Binding(get: { s.autohausMobil }, set: { s.autohausMobil = $0 }))
                            EinstellungenTextfeldKarte(title: "Fax", placeholder: "optional", text: Binding(get: { s.autohausFax }, set: { s.autohausFax = $0 }))
                            EinstellungenTextfeldKarte(title: "E-Mail", placeholder: "info@autohaus.de", text: Binding(get: { s.autohausEmail }, set: { s.autohausEmail = $0 }))
                            EinstellungenTextfeldKarte(title: "Website", placeholder: "www.autohaus.de", text: Binding(get: { s.autohausWebsite }, set: { s.autohausWebsite = $0 }))
                        }
                    }

                    EinstellungenAbschnittKarte(title: "Recht und Steuern", subtitle: "Typische Pflichtangaben vieler Autohaeuser", systemImage: "doc.text.magnifyingglass", tint: AppTheme.primaryRed) {
                        VStack(spacing: 12) {
                            EinstellungenTextfeldKarte(title: "Steuernummer", placeholder: "z. B. 12/345/67890", text: Binding(get: { s.autohausSteuernummer }, set: { s.autohausSteuernummer = $0 }))
                            EinstellungenTextfeldKarte(title: "USt-IdNr.", placeholder: "z. B. DE123456789", text: Binding(get: { s.autohausUstId }, set: { s.autohausUstId = $0 }))
                            EinstellungenTextfeldKarte(title: "Handelsregister", placeholder: "z. B. HRB 12345", text: Binding(get: { s.autohausHandelsregister }, set: { s.autohausHandelsregister = $0 }))
                            EinstellungenTextfeldKarte(title: "Registergericht", placeholder: "z. B. Amtsgericht Berlin", text: Binding(get: { s.autohausRegistergericht }, set: { s.autohausRegistergericht = $0 }))
                        }
                    }

                    EinstellungenAbschnittKarte(title: "Bankverbindung", subtitle: "Fuer Anzahlungen, Ueberweisungen und spaetere Dokumente", systemImage: "building.columns.circle.fill", tint: AppTheme.primaryBlue) {
                        VStack(spacing: 12) {
                            EinstellungenTextfeldKarte(title: "Bankname", placeholder: "z. B. Sparkasse Musterstadt", text: Binding(get: { s.autohausBankname }, set: { s.autohausBankname = $0 }))
                            EinstellungenTextfeldKarte(title: "IBAN", placeholder: "z. B. DE12 3456 7890 1234 5678 90", text: Binding(get: { s.autohausIban }, set: { s.autohausIban = $0 }))
                            EinstellungenTextfeldKarte(title: "BIC", placeholder: "z. B. ABCDDEFFXXX", text: Binding(get: { s.autohausBic }, set: { s.autohausBic = $0 }))
                        }
                    }
                }
            }
            .padding()
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationTitle("Mein Autohaus")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: logoItem) { _, neuerWert in
            guard let neuerWert else { return }
            Task {
                await speichereLogo(item: neuerWert)
            }
        }
    }

    @MainActor
    private func speichereLogo(item: PhotosPickerItem) async {
        guard let s else { return }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                logoStatusText = "Logo konnte nicht geladen werden."
                logoStatusFarbe = .red
                logoItem = nil
                return
            }
            guard let image = UIImage(data: data) else {
                logoStatusText = "Die ausgewaehlte Datei ist kein gueltiges Bild."
                logoStatusFarbe = .red
                logoItem = nil
                return
            }
            s.autohausLogoData = image.jpegData(compressionQuality: 0.88)
            logoStatusText = "Logo gespeichert."
            logoStatusFarbe = .green
            logoItem = nil
        } catch {
            logoStatusText = "Logo konnte nicht gespeichert werden: \(error.localizedDescription)"
            logoStatusFarbe = .red
            logoItem = nil
        }
    }
}

struct SupabaseTestLoginView: View {
    @Query private var einstellungen: [AppEinstellung]
    @State private var email = ""
    @State private var passwort = ""
    @State private var laeuft = false
    @State private var statusText = "Noch kein Login ausgefuehrt."
    @State private var statusFarbe: Color = .secondary
    @State private var zugangsTokenVorschau = ""
    private var cloudFreigegeben: Bool {
        guard let s = einstellungen.first else { return false }
        return s.cloudFreigegebenAufDiesemGeraet && s.benutzerRolle == SupabaseBenutzerRollen.chef.rawValue
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                EinstellungenHeroCard(
                    title: "Cloud Login (Test)",
                    subtitle: "Teste direkt, ob dein Supabase Benutzer aus der App erreichbar ist.",
                    systemImage: "icloud.fill",
                    gradientColors: [AppTheme.accentTeal, AppTheme.primaryBlue]
                )

                if !cloudFreigegeben {
                    EinstellungenInfoLeiste(text: "Cloud ist auf diesem Geraet nicht freigegeben. Ein Admin muss die Cloud-Freigabe unter Admin & Sicherheit aktivieren.", tint: AppTheme.primaryRed)
                }

                EinstellungenAbschnittKarte(title: "Anmeldedaten", subtitle: "Nur fuer den Verbindungstest", systemImage: "person.crop.circle.badge.checkmark", tint: AppTheme.accentTeal) {
                    VStack(spacing: 12) {
                        EinstellungenInfoLeiste(text: "Mit dieser Seite testest du, ob Supabase Login mit deinem Test-User funktioniert.", tint: AppTheme.accentTeal)
                        EinstellungenTextfeldKarte(title: "E-Mail", placeholder: "name@firma.de", text: $email)
                        EinstellungenSecureFieldKarte(title: "Passwort", placeholder: "Passwort", text: $passwort)

                        Button {
                            Task { await fuehreLoginAus() }
                        } label: {
                            HStack {
                                Spacer()
                                if laeuft {
                                    ProgressView()
                                        .tint(.white)
                                }
                                Text(laeuft ? "Anmeldung laeuft..." : "Test-Login starten")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                            .padding(.vertical, 14)
                            .background(
                                LinearGradient(colors: [AppTheme.accentTeal, AppTheme.primaryBlue], startPoint: .leading, endPoint: .trailing)
                            )
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .disabled(!cloudFreigegeben || laeuft || email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passwort.isEmpty)
                        .opacity(!cloudFreigegeben || laeuft || email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passwort.isEmpty ? 0.65 : 1)
                    }
                }

                EinstellungenAbschnittKarte(title: "Ergebnis", subtitle: "Rueckmeldung vom Cloud-Test", systemImage: "checkmark.message.fill", tint: statusFarbe) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(statusText)
                            .foregroundStyle(statusFarbe)
                        if !zugangsTokenVorschau.isEmpty {
                            Text("Token Vorschau: \(zugangsTokenVorschau)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationTitle("Cloud Login (Test)")
        .navigationBarTitleDisplayMode(.inline)
    }

    @MainActor
    private func fuehreLoginAus() async {
        guard cloudFreigegeben else {
            statusText = "Cloud ist auf diesem Geraet nicht freigegeben."
            statusFarbe = .red
            return
        }

        guard SupabaseProjektKonfiguration.istGueltig else {
            statusText = "Supabase Konfiguration fehlt. Bitte URL und anon Key pruefen."
            statusFarbe = .red
            return
        }

        laeuft = true
        defer { laeuft = false }

        do {
            let antwort = try await SupabaseAuthClient.login(
                email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                passwort: passwort
            )
            let userMail = antwort.user?.email ?? email
            SupabaseSitzungsspeicher.speichern(loginAntwort: antwort, email: userMail)
            statusText = "Login erfolgreich fuer \(userMail)."
            statusFarbe = .green
            zugangsTokenVorschau = String(antwort.access_token.prefix(24)) + "..."
        } catch {
            statusText = error.localizedDescription
            statusFarbe = .red
            zugangsTokenVorschau = ""
        }
    }
}

struct CloudZusammenarbeitView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var fahrzeuge: [Fahrzeug]
    @Query private var einstellungen: [AppEinstellung]
    private var s: AppEinstellung? { einstellungen.first }

    @State private var laeuftUpload = false
    @State private var laeuftDownload = false
    @State private var statusText = "Noch kein Cloud-Abgleich gestartet."
    @State private var statusFarbe: Color = .secondary
    @State private var sitzung = SupabaseSitzungsspeicher.laden()
    @State private var autoSyncStatus = "Bereit"
    @State private var autoSyncAktiv = false
    @State private var letzteSyncText = "Nie"
    @State private var ausgewaehlterZeitraum: CloudAnalyseZeitraum = .alle
    private var cloudFreigegeben: Bool {
        guard let s else { return false }
        return s.cloudFreigegebenAufDiesemGeraet && s.benutzerRolle == SupabaseBenutzerRollen.chef.rawValue
    }

    private var fahrzeugeMitFIN: [Fahrzeug] {
        fahrzeuge.filter { !$0.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var fahrzeugeOhneFIN: Int {
        fahrzeuge.count - fahrzeugeMitFIN.count
    }

    private var bestandFahrzeuge: [Fahrzeug] {
        gefilterteFahrzeuge(in: .bestand)
    }

    private var reservierteFahrzeuge: [Fahrzeug] {
        gefilterteFahrzeuge(in: .reserviert)
    }

    private var verkaufteFahrzeuge: [Fahrzeug] {
        gefilterteFahrzeuge(in: .verkauft)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                EinstellungenHeroCard(
                    title: "Cloud Zusammenarbeit",
                    subtitle: "Gleiche Bestand, Reservierungen und Verkaeufe getrennt ueber Supabase ab.",
                    systemImage: "person.3.sequence.fill",
                    gradientColors: [AppTheme.accentTeal, AppTheme.accentMint]
                )

                if !cloudFreigegeben {
                    EinstellungenInfoLeiste(text: "Cloud ist auf diesem Geraet gesperrt. Ein Admin muss die Cloud-Freigabe in Admin & Sicherheit aktivieren.", tint: AppTheme.primaryRed)
                }

                if s?.autoSyncAktiv == true {
                    EinstellungenAbschnittKarte(title: "Auto-Sync Status", subtitle: "Automatische Synchronisation", systemImage: "arrow.triangle.2.circlepath.circle.fill", tint: AppTheme.accentMint) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(AppTheme.accentMint)
                                Text("Aktiv")
                                    .font(.headline.weight(.semibold))
                                Spacer()
                                Text(autoSyncStatus)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Divider()

                            HStack {
                                Text("Letzte Synchronisation:")
                                Spacer()
                                Text(letzteSyncText)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }

                            EinstellungenInfoLeiste(text: "Auto-Sync versucht automatisch alle 5 Minuten den Bestand abzugleichen, wenn Cloud-Anmeldung aktiv ist.", tint: AppTheme.accentMint)
                        }
                    }
                }

                EinstellungenAbschnittKarte(title: "Cloud-Auswertung", subtitle: "Aufgeschluesselt nach Bereich und Zeitraum", systemImage: "chart.bar.xaxis", tint: AppTheme.accentAmber) {
                    VStack(spacing: 14) {
                        EinstellungenPickerKarte(
                            title: "Zeitraum fuer Anzeige",
                            tint: AppTheme.accentAmber,
                            selection: $ausgewaehlterZeitraum,
                            options: CloudAnalyseZeitraum.allCases.map { ($0.label, $0) }
                        )

                        EinstellungenInfoLeiste(text: "Der Zeitraum filtert die Anzeige. Der Upload speichert weiterhin den kompletten lokalen Datenbestand in die drei Cloud-Bereiche.", tint: AppTheme.accentAmber)

                        CloudBereichKennzahlenKarte(bereich: .bestand, fahrzeuge: bestandFahrzeuge)
                        CloudBereichKennzahlenKarte(bereich: .reserviert, fahrzeuge: reservierteFahrzeuge)
                        CloudBereichKennzahlenKarte(bereich: .verkauft, fahrzeuge: verkaufteFahrzeuge)
                    }
                }

                EinstellungenAbschnittKarte(title: "Team-Zugang", subtitle: "Aktuelle Cloud-Sitzung", systemImage: "person.crop.circle.fill.badge.checkmark", tint: AppTheme.accentTeal) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(sitzung?.email ?? "Nicht angemeldet")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(sitzung == nil ? AppTheme.primaryRed : AppTheme.accentMint)

                        EinstellungenInfoLeiste(text: sitzung == nil ? "Bitte zuerst im Bereich Cloud Login (Test) anmelden." : "Die Anmeldung ist gespeichert. Der Access-Token wird bei Bedarf automatisch erneuert.", tint: sitzung == nil ? AppTheme.primaryRed : AppTheme.accentTeal)

                        if sitzung != nil {
                            Button {
                                SupabaseSitzungsspeicher.loeschen()
                                sitzung = nil
                                statusText = "Cloud-Anmeldung wurde entfernt."
                                autoSyncStatus = "Beendet"
                                statusFarbe = .secondary
                            } label: {
                                HStack {
                                    Spacer()
                                    Text("Cloud-Abmeldung")
                                        .fontWeight(.semibold)
                                    Spacer()
                                }
                                .padding(.vertical, 12)
                                .background(Color.red.opacity(0.12))
                                .foregroundStyle(Color.red)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                    }
                }

                EinstellungenAbschnittKarte(title: "Bestandsabgleich", subtitle: "Manueller Team-Sync fuer drei Cloud-Bereiche", systemImage: "arrow.triangle.2.circlepath.circle.fill", tint: AppTheme.primaryBlue) {
                    VStack(spacing: 12) {
                        HStack(spacing: 12) {
                            EinstellungenStatPill(title: "Lokal", value: "\(fahrzeuge.count)", tint: AppTheme.primaryBlue)
                            EinstellungenStatPill(title: "Sync-faehig", value: "\(fahrzeugeMitFIN.count)", tint: AppTheme.accentMint)
                            EinstellungenStatPill(title: "Ohne FIN", value: "\(fahrzeugeOhneFIN)", tint: AppTheme.accentAmber)
                        }

                        HStack(spacing: 12) {
                            EinstellungenStatPill(title: "Bestand", value: "\(fahrzeugeMitFIN.filter { CloudSyncBereich.bestand.enthaelt($0) }.count)", tint: CloudSyncBereich.bestand.tint)
                            EinstellungenStatPill(title: "Reserviert", value: "\(fahrzeugeMitFIN.filter { CloudSyncBereich.reserviert.enthaelt($0) }.count)", tint: CloudSyncBereich.reserviert.tint)
                            EinstellungenStatPill(title: "Verkauft", value: "\(fahrzeugeMitFIN.filter { CloudSyncBereich.verkauft.enthaelt($0) }.count)", tint: CloudSyncBereich.verkauft.tint)
                        }

                        EinstellungenInfoLeiste(text: "Als gemeinsamer Schluessel wird die Fahrgestellnummer verwendet. Gespeichert wird getrennt in fahrzeuge_bestand, fahrzeuge_reserviert und fahrzeuge_verkauft. Fahrzeuge ohne FIN werden uebersprungen.", tint: AppTheme.primaryBlue)

                        Button {
                            Task { await ladeInCloud() }
                        } label: {
                            syncButtonLabel(text: laeuftUpload ? "Upload laeuft..." : "Lokalen Bestand in die Cloud hochladen", tintA: AppTheme.primaryRed, tintB: AppTheme.accentAmber, loading: laeuftUpload)
                        }
                        .disabled(!cloudFreigegeben || sitzung == nil || laeuftUpload || laeuftDownload)
                        .opacity(!cloudFreigegeben || sitzung == nil || laeuftUpload || laeuftDownload ? 0.65 : 1)

                        Button {
                            Task { await ladeAusCloud() }
                        } label: {
                            syncButtonLabel(text: laeuftDownload ? "Download laeuft..." : "Cloud-Bestand ins Geraet laden", tintA: AppTheme.accentMint, tintB: AppTheme.accentTeal, loading: laeuftDownload)
                        }
                        .disabled(!cloudFreigegeben || sitzung == nil || laeuftUpload || laeuftDownload)
                        .opacity(!cloudFreigegeben || sitzung == nil || laeuftUpload || laeuftDownload ? 0.65 : 1)
                    }
                }

                EinstellungenAbschnittKarte(title: "Status", subtitle: "Letzte Rueckmeldung", systemImage: "text.bubble.fill", tint: statusFarbe) {
                    Text(statusText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(statusFarbe)
                }
            }
            .padding()
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationTitle("Cloud Zusammenarbeit")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            sitzung = SupabaseSitzungsspeicher.laden()
            autoSyncAktiv = s?.autoSyncAktiv ?? true
            aktualisiereAutoSyncUI()
        }
    }

    @ViewBuilder
    private func syncButtonLabel(text: String, tintA: Color, tintB: Color, loading: Bool) -> some View {
        HStack {
            Spacer()
            if loading {
                ProgressView()
                    .tint(.white)
            }
            Text(text)
                .fontWeight(.semibold)
            Spacer()
        }
        .padding(.vertical, 14)
        .background(LinearGradient(colors: [tintA, tintB], startPoint: .leading, endPoint: .trailing))
        .foregroundStyle(.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @MainActor
    private func ladeInCloud() async {
        guard cloudFreigegeben else {
            statusText = "Cloud ist auf diesem Geraet nicht freigegeben."
            statusFarbe = .red
            return
        }

        laeuftUpload = true
        defer { laeuftUpload = false }

        do {
            let accessToken = try await SupabaseSitzungsspeicher.gueltigesAccessToken()
            let ergebnis = try await SupabaseFahrzeugSyncClient.speichereAlleBereiche(fahrzeugeMitFIN, accessToken: accessToken)
            let medienErgebnis = try await synchronisiereMedienInCloud(fahrzeuge: fahrzeugeMitFIN, accessToken: accessToken)
            sitzung = SupabaseSitzungsspeicher.laden()
            statusText = "Upload erfolgreich. Bestand: \(ergebnis[.bestand] ?? 0), Reserviert: \(ergebnis[.reserviert] ?? 0), Verkauft: \(ergebnis[.verkauft] ?? 0). Medien: \(medienErgebnis.bilder) Bilder, \(medienErgebnis.dokumente) Dokumente. \(fahrzeugeOhneFIN) Fahrzeuge ohne FIN wurden uebersprungen."
            statusFarbe = .green
            SupabaseSyncAutomat.markiereSyncAlsDone()
            updateLetzteSyncText()
        } catch {
            statusText = error.localizedDescription
            statusFarbe = .red
        }
    }

    @MainActor
    private func ladeAusCloud() async {
        guard cloudFreigegeben else {
            statusText = "Cloud ist auf diesem Geraet nicht freigegeben."
            statusFarbe = .red
            return
        }

        laeuftDownload = true
        defer { laeuftDownload = false }

        do {
            let accessToken = try await SupabaseSitzungsspeicher.gueltigesAccessToken()
            let datensaetze = try await SupabaseFahrzeugSyncClient.ladeAlleBereiche(accessToken: accessToken)
            let zusammengefuehrt = CloudSyncBereich.allCases.flatMap { datensaetze[$0] ?? [] }
            let ergebnis = uebernehmeCloudDatensaetze(zusammengefuehrt)
            let medienErgebnis = try await synchronisiereMedienAusCloud(accessToken: accessToken)
            try? modelContext.save()
            sitzung = SupabaseSitzungsspeicher.laden()
            let detailsText = medienErgebnis.details.isEmpty ? "keine Medien gefunden" : medienErgebnis.details.joined(separator: " | ")
            statusText = "Download erfolgreich: \(ergebnis.neu) neu, \(ergebnis.aktualisiert) aktualisiert, \(ergebnis.uebersprungen) uebersprungen. Medien: \(medienErgebnis.bilder) Bilder, \(medienErgebnis.dokumente) Dokumente bei \(medienErgebnis.fahrzeugeMitMedien) Fahrzeugen, Fehlerdateien: \(medienErgebnis.fehlerDateien). Details: \(detailsText). Cloud gelesen aus Bestand: \(datensaetze[.bestand]?.count ?? 0), Reserviert: \(datensaetze[.reserviert]?.count ?? 0), Verkauft: \(datensaetze[.verkauft]?.count ?? 0)."
            statusFarbe = .green
            SupabaseSyncAutomat.markiereSyncAlsDone()
            if let s = s {
                s.letzteSyncAm = Date.now
                try? modelContext.save()
            }
            updateLetzteSyncText()
        } catch {
            statusText = error.localizedDescription
            statusFarbe = .red
        }
    }

    private func uebernehmeCloudDatensaetze(_ datensaetze: [[String: Any]]) -> (neu: Int, aktualisiert: Int, uebersprungen: Int) {
        var bestehend = Dictionary(uniqueKeysWithValues: fahrzeuge.compactMap { fahrzeug in
            let fin = fahrzeug.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines)
            return fin.isEmpty ? nil : (fin, fahrzeug)
        })

        var neue = 0
        var aktualisierte = 0
        var uebersprungen = 0

        for row in datensaetze {
            let fin = SupabaseFahrzeugMapper.fahrgestellnummer(from: row).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fin.isEmpty else {
                uebersprungen += 1
                continue
            }

            if let lokalesFahrzeug = bestehend[fin] {
                SupabaseFahrzeugMapper.wende(row: row, auf: lokalesFahrzeug)
                aktualisierte += 1
            } else {
                let neu = SupabaseFahrzeugMapper.neuesFahrzeug(from: row)
                modelContext.insert(neu)
                bestehend[fin] = neu
                neue += 1
            }
        }

        return (neue, aktualisierte, uebersprungen)
    }

    private func updateLetzteSyncText() {
        if let lastSync = SupabaseSyncAutomat.letzteSyncZeit() {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            formatter.locale = Locale(identifier: "de_DE")
            letzteSyncText = formatter.string(from: lastSync)
        }
    }

    private func aktualisiereAutoSyncUI() {
        updateLetzteSyncText()
        autoSyncStatus = SupabaseSyncAutomat.solleSynchen() ? "Bereit zum Sync" : "Wartet (naechstes Sync in ~5 min)"
    }

    private func gefilterteFahrzeuge(in bereich: CloudSyncBereich) -> [Fahrzeug] {
        fahrzeugeMitFIN.filter { fahrzeug in
            guard bereich.enthaelt(fahrzeug) else { return false }
            return ausgewaehlterZeitraum.enthaelt(datum: relevantesDatum(for: fahrzeug, in: bereich))
        }
    }

    private func relevantesDatum(for fahrzeug: Fahrzeug, in bereich: CloudSyncBereich) -> Date {
        switch bereich {
        case .bestand:
            return fahrzeug.erstelltAm
        case .reserviert:
            return fahrzeug.reserviertAm ?? fahrzeug.erstelltAm
        case .verkauft:
            return fahrzeug.verkaufsdatum ?? fahrzeug.archiviertAm ?? fahrzeug.erstelltAm
        }
    }

    private func synchronisiereMedienInCloud(fahrzeuge: [Fahrzeug], accessToken: String) async throws -> (bilder: Int, dokumente: Int) {
        var bilderCount = 0
        var dokumenteCount = 0

        for fahrzeug in fahrzeuge {
            let fin = fahrzeug.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fin.isEmpty else { continue }

            let erwartetePfade = erwarteteCloudMedienPfade(for: fahrzeug)
            let cloudPfade = Set(try await SupabaseStorageClient.listeDateien(fahrzeugFIN: fin, accessToken: accessToken))
            let zuLoeschendePfade = cloudPfade.subtracting(erwartetePfade)
            for pfad in zuLoeschendePfade {
                try await SupabaseStorageClient.loescheDatei(pfad: pfad, accessToken: accessToken)
            }

            for bild in fahrzeug.bilder.sorted(by: { $0.reihenfolge < $1.reihenfolge }) {
                let pfad = "\(fin)/image/img_\(bild.reihenfolge).jpg"
                try await SupabaseStorageClient.uploadDatei(
                    pfad: pfad,
                    daten: bild.bildData,
                    contentType: "image/jpeg",
                    accessToken: accessToken
                )
                bilderCount += 1
            }

            for dokument in fahrzeug.dokumente.sorted(by: { $0.reihenfolge < $1.reihenfolge }) {
                let safeTyp = dokument.typ.replacingOccurrences(of: " ", with: "_")
                let safeDateiname = dokument.dateiname.replacingOccurrences(of: " ", with: "_")
                let pfad = "\(fin)/pdf/doc_\(dokument.reihenfolge)_\(safeTyp)_\(safeDateiname)"
                let contentType = istPDFData(dokument.dokumentData) ? "application/pdf" : "image/jpeg"
                try await SupabaseStorageClient.uploadDatei(
                    pfad: pfad,
                    daten: dokument.dokumentData,
                    contentType: contentType,
                    accessToken: accessToken
                )
                dokumenteCount += 1
            }
        }

        return (bilderCount, dokumenteCount)
    }

    private func erwarteteCloudMedienPfade(for fahrzeug: Fahrzeug) -> Set<String> {
        let fin = fahrzeug.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fin.isEmpty else { return [] }

        var pfade = Set<String>()
        for bild in fahrzeug.bilder.sorted(by: { $0.reihenfolge < $1.reihenfolge }) {
            pfade.insert("\(fin)/image/img_\(bild.reihenfolge).jpg")
        }

        for dokument in fahrzeug.dokumente.sorted(by: { $0.reihenfolge < $1.reihenfolge }) {
            let safeTyp = dokument.typ.replacingOccurrences(of: " ", with: "_")
            let safeDateiname = dokument.dateiname.replacingOccurrences(of: " ", with: "_")
            pfade.insert("\(fin)/pdf/doc_\(dokument.reihenfolge)_\(safeTyp)_\(safeDateiname)")
        }

        return pfade
    }

    private func synchronisiereMedienAusCloud(accessToken: String) async throws -> (bilder: Int, dokumente: Int, fahrzeugeMitMedien: Int, fehlerDateien: Int, details: [String]) {
        var bilderCount = 0
        var dokumenteCount = 0
        var fahrzeugeMitMedien = 0
        var fehlerDateien = 0
        var details: [String] = []

        let alleFahrzeuge = (try? modelContext.fetch(FetchDescriptor<Fahrzeug>())) ?? fahrzeuge
        let zielFahrzeuge = alleFahrzeuge.filter { !$0.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        for fahrzeug in zielFahrzeuge {
            let fin = fahrzeug.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fin.isEmpty else { continue }

            let dateien = try await SupabaseStorageClient.listeDateien(fahrzeugFIN: fin, accessToken: accessToken)
            guard !dateien.isEmpty else { continue }
            fahrzeugeMitMedien += 1

            for bild in fahrzeug.bilder {
                modelContext.delete(bild)
            }
            fahrzeug.bilder.removeAll()

            for dokument in fahrzeug.dokumente {
                modelContext.delete(dokument)
            }
            fahrzeug.dokumente.removeAll()

            var fahrzeugBilder = 0
            var fahrzeugDokumente = 0
            for dateiName in dateien {
                let pfad = dateiName
                let daten: Data
                do {
                    daten = try await SupabaseStorageClient.downloadDatei(pfad: pfad, accessToken: accessToken)
                } catch {
                    fehlerDateien += 1
                    continue
                }

                if dateiName.contains("/image/") || dateiName.contains("img_") {
                    let reihenfolge = parseReihenfolge(aus: dateiName, prefix: "img_")
                    let bild = FahrzeugBild(reihenfolge: reihenfolge, bildData: daten, fahrzeug: fahrzeug)
                    fahrzeug.bilder.append(bild)
                    modelContext.insert(bild)
                    bilderCount += 1
                    fahrzeugBilder += 1
                } else if dateiName.contains("/pdf/") || dateiName.contains("doc_") {
                    let reihenfolge = parseReihenfolge(aus: dateiName, prefix: "doc_")
                    let typ = parseDokumentTyp(aus: dateiName)
                    let dateiname = parseDokumentDateiname(aus: dateiName)
                    let dokument = FahrzeugDokument(
                        reihenfolge: reihenfolge,
                        typ: typ,
                        dateiname: dateiname,
                        dokumentData: daten,
                        fahrzeug: fahrzeug
                    )
                    fahrzeug.dokumente.append(dokument)
                    modelContext.insert(dokument)
                    dokumenteCount += 1
                    fahrzeugDokumente += 1
                }
            }

            details.append("\(fin): B=\(fahrzeugBilder), D=\(fahrzeugDokumente)")
        }

        return (bilderCount, dokumenteCount, fahrzeugeMitMedien, fehlerDateien, details)
    }

    private func parseReihenfolge(aus dateiname: String, prefix: String) -> Int {
        guard let range = dateiname.range(of: prefix) else { return 0 }
        let tail = dateiname[range.upperBound...]
        let nummer = tail.prefix { $0.isNumber }
        return Int(nummer) ?? 0
    }

    private func parseDokumentTyp(aus dateiname: String) -> String {
        let teile = dateiname.split(separator: "_")
        guard teile.count >= 3 else { return "Scan" }
        return String(teile[2])
    }

    private func parseDokumentDateiname(aus dateiname: String) -> String {
        guard let last = dateiname.split(separator: "/").last else { return "Dokument.pdf" }
        return String(last)
    }

    private func istPDFData(_ daten: Data) -> Bool {
        guard daten.count >= 4 else { return false }
        return Array(daten.prefix(4)) == [0x25, 0x50, 0x44, 0x46]
    }
}

private struct CloudMedienSyncZeile: Identifiable {
    let id: String
    let name: String
    let fin: String
    let lokaleBilder: Int
    let cloudBilder: Int
    let lokaleDokumente: Int
    let cloudDokumente: Int
    let fehlenInCloud: Int
    let nurInCloud: Int

    var istSynchron: Bool {
        fehlenInCloud == 0 && nurInCloud == 0
    }
}

struct CloudMedienSyncStatusView: View {
    @Query private var fahrzeuge: [Fahrzeug]
    @Query private var einstellungen: [AppEinstellung]

    @State private var sitzung = SupabaseSitzungsspeicher.laden()
    @State private var laedt = false
    @State private var statusText = "Noch kein Abgleich ausgefuehrt."
    @State private var statusFarbe: Color = .secondary
    @State private var zeilen: [CloudMedienSyncZeile] = []

    private var fahrzeugeMitFIN: [Fahrzeug] {
        fahrzeuge.filter { !$0.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    private var cloudFreigegeben: Bool {
        guard let s = einstellungen.first else { return false }
        return s.cloudFreigegebenAufDiesemGeraet && s.benutzerRolle == SupabaseBenutzerRollen.chef.rawValue
    }

    private var gesamtLokalBilder: Int { zeilen.reduce(0) { $0 + $1.lokaleBilder } }
    private var gesamtCloudBilder: Int { zeilen.reduce(0) { $0 + $1.cloudBilder } }
    private var gesamtLokalDokumente: Int { zeilen.reduce(0) { $0 + $1.lokaleDokumente } }
    private var gesamtCloudDokumente: Int { zeilen.reduce(0) { $0 + $1.cloudDokumente } }
    private var gesamtFehlenInCloud: Int { zeilen.reduce(0) { $0 + $1.fehlenInCloud } }
    private var gesamtNurInCloud: Int { zeilen.reduce(0) { $0 + $1.nurInCloud } }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                EinstellungenHeroCard(
                    title: "Medien-Sync Status",
                    subtitle: "Sieh pro Fahrzeug, ob Bilder und Dokumente lokal und in der Cloud uebereinstimmen.",
                    systemImage: "photo.on.rectangle.angled",
                    gradientColors: [AppTheme.accentMint, AppTheme.accentTeal]
                )

                EinstellungenAbschnittKarte(title: "Aktion", subtitle: "Cloud-Medienbestand vergleichen", systemImage: "arrow.clockwise", tint: AppTheme.primaryBlue) {
                    VStack(spacing: 10) {
                        Button {
                            Task { await aktualisiereMedienStatus() }
                        } label: {
                            HStack {
                                Spacer()
                                if laedt {
                                    ProgressView().tint(.white)
                                }
                                Text(laedt ? "Pruefung laeuft..." : "Status jetzt aktualisieren")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                            .padding(.vertical, 12)
                            .background(LinearGradient(colors: [AppTheme.primaryBlue, AppTheme.accentTeal], startPoint: .leading, endPoint: .trailing))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .disabled(laedt)

                        Text(statusText)
                            .font(.footnote)
                            .foregroundStyle(statusFarbe)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                EinstellungenAbschnittKarte(title: "Uebersicht", subtitle: "Summen aus dem letzten Vergleich", systemImage: "chart.bar.fill", tint: AppTheme.accentAmber) {
                    VStack(spacing: 12) {
                        HStack(spacing: 12) {
                            EinstellungenStatPill(title: "Lokal Bilder", value: "\(gesamtLokalBilder)", tint: AppTheme.primaryBlue)
                            EinstellungenStatPill(title: "Cloud Bilder", value: "\(gesamtCloudBilder)", tint: AppTheme.accentMint)
                            EinstellungenStatPill(title: "Fehlen", value: "\(gesamtFehlenInCloud)", tint: AppTheme.primaryRed)
                        }
                        HStack(spacing: 12) {
                            EinstellungenStatPill(title: "Lokal Doks", value: "\(gesamtLokalDokumente)", tint: AppTheme.primaryBlue)
                            EinstellungenStatPill(title: "Cloud Doks", value: "\(gesamtCloudDokumente)", tint: AppTheme.accentMint)
                            EinstellungenStatPill(title: "Nur Cloud", value: "\(gesamtNurInCloud)", tint: AppTheme.accentAmber)
                        }
                    }
                }

                EinstellungenAbschnittKarte(title: "Fahrzeugdetails", subtitle: "Abweichungen je FIN", systemImage: "list.bullet.rectangle", tint: AppTheme.accentTeal) {
                    VStack(spacing: 10) {
                        if zeilen.isEmpty {
                            Text("Noch keine Daten. Bitte oben auf Status jetzt aktualisieren tippen.")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            ForEach(zeilen) { zeile in
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(zeile.name)
                                                .font(.subheadline.weight(.semibold))
                                            Text("FIN: \(zeile.fin)")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Label(zeile.istSynchron ? "OK" : "Abweichung", systemImage: zeile.istSynchron ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(zeile.istSynchron ? .green : .orange)
                                    }

                                    HStack(spacing: 8) {
                                        EinstellungenStatPill(title: "B lokal", value: "\(zeile.lokaleBilder)", tint: AppTheme.primaryBlue)
                                        EinstellungenStatPill(title: "B cloud", value: "\(zeile.cloudBilder)", tint: AppTheme.accentMint)
                                        EinstellungenStatPill(title: "D lokal", value: "\(zeile.lokaleDokumente)", tint: AppTheme.primaryBlue)
                                        EinstellungenStatPill(title: "D cloud", value: "\(zeile.cloudDokumente)", tint: AppTheme.accentMint)
                                    }

                                    HStack(spacing: 8) {
                                        EinstellungenStatPill(title: "Fehlt in Cloud", value: "\(zeile.fehlenInCloud)", tint: AppTheme.primaryRed)
                                        EinstellungenStatPill(title: "Nur in Cloud", value: "\(zeile.nurInCloud)", tint: AppTheme.accentAmber)
                                    }
                                }
                                .padding(10)
                                .background(Color(.secondarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                    }
                }
            }
            .padding()
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationTitle("Medien-Sync Status")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            sitzung = SupabaseSitzungsspeicher.laden()
            if zeilen.isEmpty {
                Task { await aktualisiereMedienStatus() }
            }
        }
    }

    @MainActor
    private func aktualisiereMedienStatus() async {
        guard !laedt else { return }
        laedt = true
        defer { laedt = false }

        guard sitzung != nil else {
            statusText = "Keine Cloud-Sitzung. Bitte zuerst bei Cloud Login anmelden."
            statusFarbe = .red
            zeilen = []
            return
        }

        guard cloudFreigegeben else {
            statusText = "Cloud ist auf diesem Geraet nicht freigegeben."
            statusFarbe = .red
            zeilen = []
            return
        }

        do {
            let accessToken = try await SupabaseSitzungsspeicher.gueltigesAccessToken()
            var neueZeilen: [CloudMedienSyncZeile] = []

            for fahrzeug in fahrzeugeMitFIN {
                let fin = fahrzeug.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !fin.isEmpty else { continue }

                let erwartetePfade = erwarteteCloudMedienPfade(for: fahrzeug)
                let cloudPfade = Set(try await SupabaseStorageClient.listeDateien(fahrzeugFIN: fin, accessToken: accessToken))

                let lokaleBilder = erwartetePfade.filter { $0.contains("/image/") || $0.contains("img_") }.count
                let cloudBilder = cloudPfade.filter { $0.contains("/image/") || $0.contains("img_") }.count
                let lokaleDokumente = erwartetePfade.filter { $0.contains("/pdf/") || $0.contains("doc_") }.count
                let cloudDokumente = cloudPfade.filter { $0.contains("/pdf/") || $0.contains("doc_") }.count
                let fehlenInCloud = erwartetePfade.subtracting(cloudPfade).count
                let nurInCloud = cloudPfade.subtracting(erwartetePfade).count

                neueZeilen.append(
                    CloudMedienSyncZeile(
                        id: fin,
                        name: "\(fahrzeug.marke) \(fahrzeug.modell)",
                        fin: fin,
                        lokaleBilder: lokaleBilder,
                        cloudBilder: cloudBilder,
                        lokaleDokumente: lokaleDokumente,
                        cloudDokumente: cloudDokumente,
                        fehlenInCloud: fehlenInCloud,
                        nurInCloud: nurInCloud
                    )
                )
            }

            zeilen = neueZeilen.sorted {
                if $0.istSynchron == $1.istSynchron {
                    return $0.fin < $1.fin
                }
                return !$0.istSynchron && $1.istSynchron
            }

            let abweichungen = zeilen.filter { !$0.istSynchron }.count
            if abweichungen == 0 {
                statusText = "Pruefung abgeschlossen: Alle Medien sind synchron."
                statusFarbe = .green
            } else {
                statusText = "Pruefung abgeschlossen: \(abweichungen) Fahrzeuge mit Abweichungen."
                statusFarbe = .orange
            }
        } catch {
            statusText = error.localizedDescription
            statusFarbe = .red
            zeilen = []
        }
    }

    private func erwarteteCloudMedienPfade(for fahrzeug: Fahrzeug) -> Set<String> {
        let fin = fahrzeug.fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fin.isEmpty else { return [] }

        var pfade = Set<String>()
        for bild in fahrzeug.bilder.sorted(by: { $0.reihenfolge < $1.reihenfolge }) {
            pfade.insert("\(fin)/image/img_\(bild.reihenfolge).jpg")
        }
        for dokument in fahrzeug.dokumente.sorted(by: { $0.reihenfolge < $1.reihenfolge }) {
            let safeTyp = dokument.typ.replacingOccurrences(of: " ", with: "_")
            let safeDateiname = dokument.dateiname.replacingOccurrences(of: " ", with: "_")
            pfade.insert("\(fin)/pdf/doc_\(dokument.reihenfolge)_\(safeTyp)_\(safeDateiname)")
        }
        return pfade
    }
}

private enum CloudAnalyseZeitraum: String, CaseIterable, Hashable {
    case alle
    case letzte7Tage
    case letzte30Tage
    case letzte90Tage
    case letztesJahr

    var label: String {
        switch self {
        case .alle:
            return "Gesamt"
        case .letzte7Tage:
            return "7 Tage"
        case .letzte30Tage:
            return "30 Tage"
        case .letzte90Tage:
            return "90 Tage"
        case .letztesJahr:
            return "12 Monate"
        }
    }

    func enthaelt(datum: Date) -> Bool {
        switch self {
        case .alle:
            return true
        case .letzte7Tage:
            return datum >= Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? .distantPast
        case .letzte30Tage:
            return datum >= Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? .distantPast
        case .letzte90Tage:
            return datum >= Calendar.current.date(byAdding: .day, value: -90, to: Date()) ?? .distantPast
        case .letztesJahr:
            return datum >= Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? .distantPast
        }
    }
}

private struct CloudBereichKennzahlenKarte: View {
    let bereich: CloudSyncBereich
    let fahrzeuge: [Fahrzeug]

    private var einkaufsSumme: Double {
        fahrzeuge.reduce(0) { $0 + $1.einkaufspreis }
    }

    private var verkaufsSumme: Double {
        fahrzeuge.reduce(0) { $0 + ($1.verkaufspreis ?? 0) }
    }

    private var beispiele: [Fahrzeug] {
        Array(fahrzeuge.sorted { $0.fahrzeugNummer < $1.fahrzeugNummer }.prefix(3))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(bereich.titel, systemImage: bereich.systemImage)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(bereich.tint)
                Spacer()
                Text("\(fahrzeuge.count) Fahrzeuge")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Text(bereich.untertitel)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                EinstellungenStatPill(title: "Anzahl", value: "\(fahrzeuge.count)", tint: bereich.tint)
                EinstellungenStatPill(title: "EK", value: waehrung(einkaufsSumme), tint: AppTheme.primaryBlue)
                EinstellungenStatPill(title: "VK", value: waehrung(verkaufsSumme), tint: AppTheme.accentMint)
            }

            if beispiele.isEmpty {
                Text("Im gewaehlten Zeitraum keine Fahrzeuge in diesem Bereich.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                VStack(spacing: 8) {
                    ForEach(beispiele) { fahrzeug in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Nr. \(fahrzeug.fahrzeugNummer) · \(fahrzeug.marke) \(fahrzeug.modell)")
                                    .font(.footnote.weight(.semibold))
                                Text("FIN: \(fahrzeug.fahrgestellnummer)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 3) {
                                Text("EK \(waehrung(fahrzeug.einkaufspreis))")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(AppTheme.primaryBlue)
                                Text("VK \(waehrung(fahrzeug.verkaufspreis ?? 0))")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.accentMint)
                            }
                        }
                        .padding(12)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
            }
        }
        .padding(14)
        .background(bereich.tint.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func waehrung(_ wert: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "EUR"
        formatter.locale = Locale(identifier: "de_DE")
        return formatter.string(from: NSNumber(value: wert)) ?? "0 EUR"
    }
}

struct EinstellungenDarstellungView: View {
    @Query private var einstellungen: [AppEinstellung]
    private var s: AppEinstellung? { einstellungen.first }

    var body: some View {
        Form {
            if let s {
                Section("Anzeige") {
                    Picker("Darstellung", selection: Binding(get: { s.darstellung }, set: { s.darstellung = $0 })) {
                        Text("System").tag("system")
                        Text("Hell").tag("hell")
                        Text("Dunkel").tag("dunkel")
                    }
                    Toggle("Hinweise aktiv", isOn: Binding(get: { s.hinweiseAktiv }, set: { s.hinweiseAktiv = $0 }))
                }
            }
        }
        .navigationTitle("Darstellung")
    }
}

struct FahrzeugMaskenKonfigurationView: View {
    @Query private var einstellungen: [AppEinstellung]
    @State private var reihenfolge: [FahrzeugEingabeAbschnitt] = FahrzeugEingabeAbschnitt.standardReihenfolge
    private var s: AppEinstellung? { einstellungen.first }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                EinstellungenHeroCard(
                    title: "Eingabemasken",
                    subtitle: "Lege Standardwerte fest und ordne die Abschnitte von Fahrzeug anlegen nach deinem Ablauf.",
                    systemImage: "slider.horizontal.3",
                    gradientColors: [AppTheme.primaryRed, AppTheme.accentAmber]
                )

                if let s {
                    EinstellungenAbschnittKarte(title: "Vorgaben fuer neue Fahrzeuge", subtitle: "Standardwerte beim Anlegen", systemImage: "checkmark.seal.fill", tint: AppTheme.primaryBlue) {
                        VStack(spacing: 12) {
                            EinstellungenPickerKarte(
                                title: "Standard-Kategorie",
                                tint: AppTheme.primaryBlue,
                                selection: Binding(get: { s.standardKategorie }, set: { s.standardKategorie = $0 }),
                                options: FahrzeugOptionen.kategorien.map { ($0, $0) }
                            )
                            EinstellungenPickerKarte(
                                title: "Standard-Karosserieform",
                                tint: AppTheme.primaryBlue,
                                selection: Binding(get: { s.standardKarosserieform }, set: { s.standardKarosserieform = $0 }),
                                options: FahrzeugOptionen.karosserieformen.map { ($0, $0) }
                            )
                            EinstellungenPickerKarte(
                                title: "Standard-Getriebe",
                                tint: AppTheme.primaryBlue,
                                selection: Binding(get: { s.standardGetriebe }, set: { s.standardGetriebe = $0 }),
                                options: FahrzeugOptionen.getriebe.map { ($0, $0) }
                            )
                        }
                    }

                    EinstellungenAbschnittKarte(title: "Reihenfolge Fahrzeug anlegen", subtitle: "Passe die Abschnitts-Reihenfolge an deine Arbeitsweise an", systemImage: "arrow.up.arrow.down.circle.fill", tint: AppTheme.accentAmber) {
                        VStack(spacing: 10) {
                            ForEach(Array(reihenfolge.enumerated()), id: \.element.id) { index, abschnitt in
                                HStack(spacing: 10) {
                                    Text("\(index + 1).")
                                        .font(.footnote.weight(.bold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24, alignment: .leading)

                                    Image(systemName: "line.3.horizontal")
                                        .foregroundStyle(.secondary)

                                    Text(abschnitt.titel)
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                    HStack(spacing: 6) {
                                        Button {
                                            verschiebeAbschnitt(index: index, delta: -1)
                                        } label: {
                                            Image(systemName: "chevron.up")
                                        }
                                        .buttonStyle(.bordered)
                                        .disabled(index == 0)

                                        Button {
                                            verschiebeAbschnitt(index: index, delta: 1)
                                        } label: {
                                            Image(systemName: "chevron.down")
                                        }
                                        .buttonStyle(.bordered)
                                        .disabled(index == reihenfolge.count - 1)
                                    }
                                }
                                .padding(12)
                                .background(Color.white)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(Color.black.opacity(0.06), lineWidth: 1)
                                )
                            }

                            Button {
                                reihenfolge = FahrzeugEingabeAbschnitt.standardReihenfolge
                                speichereReihenfolge()
                            } label: {
                                HStack {
                                    Spacer()
                                    Label("Standard-Reihenfolge wiederherstellen", systemImage: "arrow.uturn.backward")
                                    Spacer()
                                }
                                .padding(.vertical, 10)
                                .background(Color.orange.opacity(0.12))
                                .foregroundStyle(.orange)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                    }
                }
            }
            .padding()
        }
        .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
        .navigationTitle("Eingabemasken")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { ladeReihenfolge() }
    }

    private func ladeReihenfolge() {
        guard let s else { return }
        reihenfolge = parseFahrzeugEingabeAbschnittReihenfolgeCSV(s.fahrzeugEingabeAbschnittReihenfolgeCSV)
    }

    private func speichereReihenfolge() {
        guard let s else { return }
        s.fahrzeugEingabeAbschnittReihenfolgeCSV = makeFahrzeugEingabeAbschnittReihenfolgeCSV(reihenfolge)
    }

    private func verschiebeAbschnitt(index: Int, delta: Int) {
        let ziel = index + delta
        guard reihenfolge.indices.contains(index), reihenfolge.indices.contains(ziel) else { return }
        let element = reihenfolge.remove(at: index)
        reihenfolge.insert(element, at: ziel)
        speichereReihenfolge()
    }
}

struct FahrzeugKategorienView: View {
    var body: some View {
        List {
            Section("Kategorien") {
                ForEach(FahrzeugOptionen.kategorien, id: \.self) { Text($0) }
            }
            Section("Karosserieformen") {
                ForEach(FahrzeugOptionen.karosserieformen, id: \.self) { Text($0) }
            }
        }
        .navigationTitle("Fahrzeugkategorien")
    }
}

struct AusstattungsKatalogView: View {
    var body: some View {
        List {
            Section("Ausstattungsmerkmale") {
                ForEach(FahrzeugOptionen.ausstattungsmerkmale, id: \.self) { Text($0) }
            }
        }
        .navigationTitle("Ausstattung")
    }
}

struct EinstellungenDatenmanagementView: View {
                            @Environment(\.modelContext) private var modelContext
                            @Query private var fahrzeuge: [Fahrzeug]
                            @Query private var warenbewegungen: [Warenbewegung]
                            @Query private var einkaufsEintraege: [EinkaufsEintrag]
                            @Query private var einstellungen: [AppEinstellung]
                            @Query private var benutzerKonten: [AppBenutzer]

                            @State private var zeigtExporter = false
                            @State private var zeigtImporter = false
                            @State private var statusText = "Noch kein Notfall-Backup erstellt."
                            @State private var statusFarbe: Color = .secondary
                            @State private var backupDokument = NotfallBackupDocument(data: Data())
                            @State private var backupDateiname = "AutoAssistenz_NotfallBackup"
                            @State private var importPaket: NotfallBackupPaket?
                            @State private var bestaetigeImport = false
                            @State private var zeigtImportPinDialog = false
                            @State private var importPinEingabe = ""

                            private var aktiveEinstellung: AppEinstellung? { einstellungen.first }

                            private var kacheln: [(String, String, Color)] {
                                [
                                    ("Fahrzeuge gesamt", "\(fahrzeuge.count)", AppTheme.primaryBlue),
                                    ("Im Archiv", "\(fahrzeuge.filter { $0.istArchiviert }.count)", AppTheme.accentAmber),
                                    ("Im Bestand", "\(fahrzeuge.filter { !$0.verkauft && !$0.istArchiviert }.count)", AppTheme.accentMint),
                                    ("Verkauft", "\(fahrzeuge.filter { $0.verkauft }.count)", AppTheme.primaryRed),
                                ]
                            }

                            var body: some View {
                                ScrollView {
                                    VStack(spacing: 18) {
                                        EinstellungenHeroCard(
                                            title: "Datenmanagement",
                                            subtitle: "Schneller Ueberblick ueber Bestand, Archiv und Verkaufszahlen.",
                                            systemImage: "archivebox.fill",
                                            gradientColors: [AppTheme.primaryBlue, AppTheme.primaryRed]
                                        )

                                        EinstellungenAbschnittKarte(title: "Kennzahlen", subtitle: "Live aus deinem Fahrzeugbestand berechnet", systemImage: "chart.bar.fill", tint: AppTheme.primaryBlue) {
                                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                                                ForEach(kacheln, id: \.0) { kachel in
                                                    VStack(alignment: .leading, spacing: 6) {
                                                        Text(kachel.0)
                                                            .font(.caption)
                                                            .foregroundStyle(.secondary)
                                                        Text(kachel.1)
                                                            .font(.title3.weight(.bold))
                                                            .foregroundStyle(kachel.2)
                                                    }
                                                    .frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
                                                    .padding(14)
                                                    .background(kachel.2.opacity(0.1))
                                                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                                }
                                            }
                                        }

                                        EinstellungenAbschnittKarte(title: "Notfall-Backup", subtitle: "Export auf USB-C-Festplatte und Wiederherstellung", systemImage: "externaldrive.fill.badge.timemachine", tint: AppTheme.accentTeal) {
                                            VStack(spacing: 12) {
                                                Button {
                                                    erstelleNotfallBackup()
                                                } label: {
                                                    HStack {
                                                        Spacer()
                                                        Text("Notfall-Backup exportieren")
                                                            .fontWeight(.semibold)
                                                        Spacer()
                                                    }
                                                    .padding(.vertical, 12)
                                                    .background(LinearGradient(colors: [AppTheme.primaryBlue, AppTheme.accentTeal], startPoint: .leading, endPoint: .trailing))
                                                    .foregroundStyle(.white)
                                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                                }

                                                Button {
                                                    starteImportMitAdminPruefung()
                                                } label: {
                                                    HStack {
                                                        Spacer()
                                                        Text("Notfall-Backup importieren")
                                                            .fontWeight(.semibold)
                                                        Spacer()
                                                    }
                                                    .padding(.vertical, 12)
                                                    .background(LinearGradient(colors: [AppTheme.accentAmber, AppTheme.primaryRed], startPoint: .leading, endPoint: .trailing))
                                                    .foregroundStyle(.white)
                                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                                }

                                                EinstellungenInfoLeiste(
                                                    text: "Export erstellt eine komplette Sicherung inklusive Fahrzeuge, Kundenangaben, Bilder, Dokumente, Warenbewegungen, Einkaufsliste und App-Einstellungen. Import ist nur fuer Admin mit PIN erlaubt.",
                                                    tint: AppTheme.accentTeal
                                                )

                                                Text(statusText)
                                                    .font(.footnote)
                                                    .foregroundStyle(statusFarbe)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                        }
                                    }
                                    .padding()
                                }
                                .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
                                .navigationTitle("Datenmanagement")
                                .navigationBarTitleDisplayMode(.inline)
                                .fileExporter(
                                    isPresented: $zeigtExporter,
                                    document: backupDokument,
                                    contentType: .json,
                                    defaultFilename: backupDateiname
                                ) { result in
                                    switch result {
                                    case .success:
                                        statusText = "Backup exportiert. Im Dateien-Dialog kannst du direkt die USB-C-Festplatte auswaehlen."
                                        statusFarbe = .green
                                    case .failure(let error):
                                        statusText = "Export fehlgeschlagen: \(error.localizedDescription)"
                                        statusFarbe = .red
                                    }
                                }
                                .fileImporter(
                                    isPresented: $zeigtImporter,
                                    allowedContentTypes: [.json],
                                    allowsMultipleSelection: false
                                ) { result in
                                    guard istImportFuerAdminErlaubt() else {
                                        statusText = "Import abgebrochen: Nur Admin mit korrekter PIN darf Notfall-Backups importieren."
                                        statusFarbe = .red
                                        return
                                    }
                                    switch result {
                                    case .success(let urls):
                                        guard let url = urls.first else { return }
                                        ladeImportDatei(url: url)
                                    case .failure(let error):
                                        statusText = "Import-Auswahl fehlgeschlagen: \(error.localizedDescription)"
                                        statusFarbe = .red
                                    }
                                }
                                .alert("Backup importieren?", isPresented: $bestaetigeImport) {
                                    Button("Abbrechen", role: .cancel) {
                                        importPaket = nil
                                    }
                                    Button("Jetzt wiederherstellen", role: .destructive) {
                                        fuehreImportAus()
                                    }
                                } message: {
                                    Text("Die aktuellen Daten werden ersetzt. Bitte nur mit einem vertrauenswuerdigen Notfall-Backup fortfahren.")
                                }
                                .alert("Admin-PIN bestaetigen", isPresented: $zeigtImportPinDialog) {
                                    SecureField("Admin-PIN", text: $importPinEingabe)
                                    Button("Abbrechen", role: .cancel) {
                                        importPinEingabe = ""
                                    }
                                    Button("Import freigeben") {
                                        validiereImportPinUndOeffneImporter()
                                    }
                                } message: {
                                    Text("Notfall-Backup Import ist nur fuer den angemeldeten Admin erlaubt.")
                                }
                            }

                            private func istImportFuerAdminErlaubt() -> Bool {
                                guard let s = aktiveEinstellung else { return false }
                                return s.adminModusAktiv && !s.adminPin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            }

                            private func starteImportMitAdminPruefung() {
                                guard istImportFuerAdminErlaubt() else {
                                    statusText = "Import gesperrt: Bitte zuerst als Admin anmelden."
                                    statusFarbe = .red
                                    return
                                }
                                importPinEingabe = ""
                                zeigtImportPinDialog = true
                            }

                            private func validiereImportPinUndOeffneImporter() {
                                guard let s = aktiveEinstellung else {
                                    statusText = "Import gesperrt: Keine Einstellungen gefunden."
                                    statusFarbe = .red
                                    return
                                }
                                guard s.adminModusAktiv else {
                                    statusText = "Import gesperrt: Admin-Modus ist nicht aktiv."
                                    statusFarbe = .red
                                    return
                                }
                                guard importPinEingabe == s.adminPin else {
                                    statusText = "Import gesperrt: Admin-PIN ist falsch."
                                    statusFarbe = .red
                                    importPinEingabe = ""
                                    return
                                }
                                importPinEingabe = ""
                                zeigtImporter = true
                            }

                            private func erstelleNotfallBackup() {
                                do {
                                    let paket = baueBackupPaket()
                                    let encoder = JSONEncoder()
                                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                                    encoder.dateEncodingStrategy = .iso8601
                                    backupDokument = NotfallBackupDocument(data: try encoder.encode(paket))

                                    let formatter = DateFormatter()
                                    formatter.dateFormat = "yyyy-MM-dd_HH-mm"
                                    backupDateiname = "AutoAssistenz_NotfallBackup_\(formatter.string(from: Date()))"
                                    zeigtExporter = true
                                    statusText = "Backup-Datei wurde vorbereitet. Bitte Zielordner (z. B. USB-C-Festplatte) waehlen."
                                    statusFarbe = .secondary
                                } catch {
                                    statusText = "Backup konnte nicht erstellt werden: \(error.localizedDescription)"
                                    statusFarbe = .red
                                }
                            }

                            private func ladeImportDatei(url: URL) {
                                guard istImportFuerAdminErlaubt() else {
                                    statusText = "Import-Datei wird abgewiesen: Keine gueltige Admin-Berechtigung."
                                    statusFarbe = .red
                                    return
                                }
                                let zugriff = url.startAccessingSecurityScopedResource()
                                defer {
                                    if zugriff { url.stopAccessingSecurityScopedResource() }
                                }

                                do {
                                    let data = try Data(contentsOf: url)
                                    let decoder = JSONDecoder()
                                    decoder.dateDecodingStrategy = .iso8601
                                    importPaket = try decoder.decode(NotfallBackupPaket.self, from: data)
                                    bestaetigeImport = true
                                    statusText = "Backup-Datei geladen. Bitte Wiederherstellung bestaetigen."
                                    statusFarbe = .secondary
                                } catch {
                                    statusText = "Import-Datei ist ungueltig: \(error.localizedDescription)"
                                    statusFarbe = .red
                                }
                            }

                            private func fuehreImportAus() {
                                guard istImportFuerAdminErlaubt() else {
                                    statusText = "Wiederherstellung abgebrochen: Nur Admin mit PIN darf importieren."
                                    statusFarbe = .red
                                    importPaket = nil
                                    return
                                }
                                guard let paket = importPaket else { return }

                                do {
                                    try loescheAlleLokalenDaten()
                                    stelleAusBackupWiederHer(paket)
                                    try modelContext.save()
                                    statusText = "Wiederherstellung erfolgreich. Bitte App einmal neu oeffnen, damit alle Ansichten frisch laden."
                                    statusFarbe = .green
                                } catch {
                                    statusText = "Wiederherstellung fehlgeschlagen: \(error.localizedDescription)"
                                    statusFarbe = .red
                                }

                                importPaket = nil
                            }

                            private func baueBackupPaket() -> NotfallBackupPaket {
                                let fahrzeugBackups = fahrzeuge.map { fahrzeug in
                                    NotfallBackupFahrzeug(
                                        erstelltAm: fahrzeug.erstelltAm,
                                        fahrzeugNummer: fahrzeug.fahrzeugNummer,
                                        briefNummer: fahrzeug.briefNummer,
                                        marke: fahrzeug.marke,
                                        d1Typ: fahrzeug.d1Typ,
                                        modell: fahrzeug.modell,
                                        hsn: fahrzeug.hsn,
                                        tsn: fahrzeug.tsn,
                                        baujahr: fahrzeug.baujahr,
                                        fahrgestellnummer: fahrzeug.fahrgestellnummer,
                                        hubraumCCM: fahrzeug.hubraumCCM,
                                        standort: fahrzeug.standort,
                                        einkaufspreis: fahrzeug.einkaufspreis,
                                        verkaufspreis: fahrzeug.verkaufspreis,
                                        verkauft: fahrzeug.verkauft,
                                        verkaufsdatum: fahrzeug.verkaufsdatum,
                                        farbe: fahrzeug.farbe,
                                        kraftstoff: fahrzeug.kraftstoff,
                                        kilometerstand: fahrzeug.kilometerstand,
                                        vorbesitzer: fahrzeug.vorbesitzer,
                                        bereifung: fahrzeug.bereifung,
                                        tuev: fahrzeug.tuev,
                                        notiz: fahrzeug.notiz,
                                        fahrzeugKategorie: fahrzeug.fahrzeugKategorie,
                                        karosserieform: fahrzeug.karosserieform,
                                        getriebe: fahrzeug.getriebe,
                                        leistungPS: fahrzeug.leistungPS,
                                        ausstattungsmerkmale: fahrzeug.ausstattungsmerkmale,
                                        unfallStatus: fahrzeug.unfallStatus,
                                        istReserviert: fahrzeug.istReserviert,
                                        reserviertAm: fahrzeug.reserviertAm,
                                        reservierungAnrede: fahrzeug.reservierungAnrede,
                                        reservierungVorname: fahrzeug.reservierungVorname,
                                        reservierungNachname: fahrzeug.reservierungNachname,
                                        reservierungStrasse: fahrzeug.reservierungStrasse,
                                        reservierungPlz: fahrzeug.reservierungPlz,
                                        reservierungOrt: fahrzeug.reservierungOrt,
                                        reservierungTelefon: fahrzeug.reservierungTelefon,
                                        reservierungEmail: fahrzeug.reservierungEmail,
                                        reservierungGeburtsdatum: fahrzeug.reservierungGeburtsdatum,
                                        reservierungAusweisnummer: fahrzeug.reservierungAusweisnummer,
                                        reservierungKaufpreis: fahrzeug.reservierungKaufpreis,
                                        reservierungNotiz: fahrzeug.reservierungNotiz,
                                        istArchiviert: fahrzeug.istArchiviert,
                                        archiviertAm: fahrzeug.archiviertAm,
                                        archivGrund: fahrzeug.archivGrund,
                                        bilder: fahrzeug.bilder.map {
                                            NotfallBackupBild(erstelltAm: $0.erstelltAm, reihenfolge: $0.reihenfolge, bildData: $0.bildData)
                                        },
                                        dokumente: fahrzeug.dokumente.map {
                                            NotfallBackupDokument(erstelltAm: $0.erstelltAm, reihenfolge: $0.reihenfolge, typ: $0.typ, dateiname: $0.dateiname, dokumentData: $0.dokumentData)
                                        }
                                    )
                                }

                                let bewegungen = warenbewegungen.map {
                                    NotfallBackupWarenbewegung(datum: $0.datum, typ: $0.typ, fahrzeugName: $0.fahrzeugName, fahrgestellnummer: $0.fahrgestellnummer, notiz: $0.notiz)
                                }

                                let einkauf = einkaufsEintraege.map {
                                    NotfallBackupEinkaufsEintrag(titel: $0.titel, menge: $0.menge, erledigt: $0.erledigt, erstelltAm: $0.erstelltAm)
                                }

                                let einstellungenBackup = einstellungen.map {
                                    NotfallBackupEinstellung(
                                        haendlerName: $0.haendlerName,
                                        standardStandort: $0.standardStandort,
                                        autohausRechtsform: $0.autohausRechtsform,
                                        autohausLeitung: $0.autohausLeitung,
                                        autohausStrasse: $0.autohausStrasse,
                                        autohausPlz: $0.autohausPlz,
                                        autohausOrt: $0.autohausOrt,
                                        autohausLand: $0.autohausLand,
                                        autohausTelefon: $0.autohausTelefon,
                                        autohausMobil: $0.autohausMobil,
                                        autohausFax: $0.autohausFax,
                                        autohausEmail: $0.autohausEmail,
                                        autohausWebsite: $0.autohausWebsite,
                                        autohausSteuernummer: $0.autohausSteuernummer,
                                        autohausUstId: $0.autohausUstId,
                                        autohausHandelsregister: $0.autohausHandelsregister,
                                        autohausRegistergericht: $0.autohausRegistergericht,
                                        autohausBankname: $0.autohausBankname,
                                        autohausIban: $0.autohausIban,
                                        autohausBic: $0.autohausBic,
                                        autohausLogoData: $0.autohausLogoData,
                                        fahrzeugEingabeAbschnittReihenfolgeCSV: $0.fahrzeugEingabeAbschnittReihenfolgeCSV,
                                        hinweiseAktiv: $0.hinweiseAktiv,
                                        standardSortierung: $0.standardSortierung,
                                        darstellung: $0.darstellung,
                                        adminPin: $0.adminPin,
                                        adminModusAktiv: $0.adminModusAktiv,
                                        standardKategorie: $0.standardKategorie,
                                        standardKarosserieform: $0.standardKarosserieform,
                                        standardGetriebe: $0.standardGetriebe,
                                        benutzerRolle: $0.benutzerRolle,
                                        adminEmail: $0.adminEmail,
                                        istErststartAbgeschlossen: $0.istErststartAbgeschlossen,
                                        cloudFreigegebenAufDiesemGeraet: $0.cloudFreigegebenAufDiesemGeraet,
                                        geraetFreigeschaltet: $0.geraetFreigeschaltet,
                                        benutzerEmailLokal: $0.benutzerEmailLokal,
                                        offenerFreigabeCode: $0.offenerFreigabeCode,
                                        offenerFreigabeEmail: $0.offenerFreigabeEmail,
                                        offenerFreigabeRolle: $0.offenerFreigabeRolle,
                                        letzteSyncAm: $0.letzteSyncAm,
                                        autoSyncAktiv: $0.autoSyncAktiv
                                    )
                                }

                                return NotfallBackupPaket(
                                    erstelltAm: Date(),
                                    appVersion: "2.0",
                                    fahrzeuge: fahrzeugBackups,
                                    warenbewegungen: bewegungen,
                                    einkaufsEintraege: einkauf,
                                    einstellungen: einstellungenBackup,
                                    benutzer: benutzerKonten.map {
                                        NotfallBackupBenutzer(
                                            email: $0.email,
                                            rolle: $0.rolle,
                                            freigabeCode: $0.freigabeCode,
                                            istAktiv: $0.istAktiv,
                                            erstelltAm: $0.erstelltAm,
                                            zuletztFreigeschaltetAm: $0.zuletztFreigeschaltetAm
                                        )
                                    }
                                )
                            }

                            private func loescheAlleLokalenDaten() throws {
                                for item in try modelContext.fetch(FetchDescriptor<Fahrzeug>()) { modelContext.delete(item) }
                                for item in try modelContext.fetch(FetchDescriptor<Warenbewegung>()) { modelContext.delete(item) }
                                for item in try modelContext.fetch(FetchDescriptor<EinkaufsEintrag>()) { modelContext.delete(item) }
                                for item in try modelContext.fetch(FetchDescriptor<AppEinstellung>()) { modelContext.delete(item) }
                                for item in try modelContext.fetch(FetchDescriptor<AppBenutzer>()) { modelContext.delete(item) }
                                try modelContext.save()
                            }

                            private func stelleAusBackupWiederHer(_ paket: NotfallBackupPaket) {
                                for e in paket.einstellungen {
                                    modelContext.insert(
                                        AppEinstellung(
                                            haendlerName: e.haendlerName,
                                            standardStandort: e.standardStandort,
                                            autohausRechtsform: e.autohausRechtsform,
                                            autohausLeitung: e.autohausLeitung,
                                            autohausStrasse: e.autohausStrasse,
                                            autohausPlz: e.autohausPlz,
                                            autohausOrt: e.autohausOrt,
                                            autohausLand: e.autohausLand,
                                            autohausTelefon: e.autohausTelefon,
                                            autohausMobil: e.autohausMobil,
                                            autohausFax: e.autohausFax,
                                            autohausEmail: e.autohausEmail,
                                            autohausWebsite: e.autohausWebsite,
                                            autohausSteuernummer: e.autohausSteuernummer,
                                            autohausUstId: e.autohausUstId,
                                            autohausHandelsregister: e.autohausHandelsregister,
                                            autohausRegistergericht: e.autohausRegistergericht,
                                            autohausBankname: e.autohausBankname,
                                            autohausIban: e.autohausIban,
                                            autohausBic: e.autohausBic,
                                            autohausLogoData: e.autohausLogoData,
                                            fahrzeugEingabeAbschnittReihenfolgeCSV: e.fahrzeugEingabeAbschnittReihenfolgeCSV,
                                            hinweiseAktiv: e.hinweiseAktiv,
                                            standardSortierung: e.standardSortierung,
                                            darstellung: e.darstellung,
                                            adminPin: e.adminPin,
                                            adminModusAktiv: e.adminModusAktiv,
                                            standardKategorie: e.standardKategorie,
                                            standardKarosserieform: e.standardKarosserieform,
                                            standardGetriebe: e.standardGetriebe,
                                            benutzerRolle: e.benutzerRolle,
                                            adminEmail: e.adminEmail,
                                            istErststartAbgeschlossen: e.istErststartAbgeschlossen,
                                            cloudFreigegebenAufDiesemGeraet: e.cloudFreigegebenAufDiesemGeraet,
                                            geraetFreigeschaltet: e.geraetFreigeschaltet,
                                            benutzerEmailLokal: e.benutzerEmailLokal,
                                            offenerFreigabeCode: e.offenerFreigabeCode,
                                            offenerFreigabeEmail: e.offenerFreigabeEmail,
                                            offenerFreigabeRolle: e.offenerFreigabeRolle,
                                            letzteSyncAm: e.letzteSyncAm,
                                            autoSyncAktiv: e.autoSyncAktiv
                                        )
                                    )
                                }

                                for b in paket.benutzer {
                                    modelContext.insert(
                                        AppBenutzer(
                                            email: b.email,
                                            rolle: b.rolle,
                                            freigabeCode: b.freigabeCode,
                                            istAktiv: b.istAktiv,
                                            erstelltAm: b.erstelltAm,
                                            zuletztFreigeschaltetAm: b.zuletztFreigeschaltetAm
                                        )
                                    )
                                }

                                for w in paket.warenbewegungen {
                                    modelContext.insert(
                                        Warenbewegung(
                                            datum: w.datum,
                                            typ: w.typ,
                                            fahrzeugName: w.fahrzeugName,
                                            fahrgestellnummer: w.fahrgestellnummer,
                                            notiz: w.notiz
                                        )
                                    )
                                }

                                for e in paket.einkaufsEintraege {
                                    modelContext.insert(
                                        EinkaufsEintrag(
                                            titel: e.titel,
                                            menge: e.menge,
                                            erledigt: e.erledigt,
                                            erstelltAm: e.erstelltAm
                                        )
                                    )
                                }

                                for f in paket.fahrzeuge {
                                    let fahrzeug = Fahrzeug(
                                        erstelltAm: f.erstelltAm,
                                        fahrzeugNummer: f.fahrzeugNummer,
                                        briefNummer: f.briefNummer,
                                        marke: f.marke,
                                        d1Typ: f.d1Typ,
                                        modell: f.modell,
                                        hsn: f.hsn,
                                        tsn: f.tsn,
                                        baujahr: f.baujahr,
                                        fahrgestellnummer: f.fahrgestellnummer,
                                        hubraumCCM: f.hubraumCCM,
                                        standort: f.standort,
                                        einkaufspreis: f.einkaufspreis,
                                        verkaufspreis: f.verkaufspreis,
                                        verkauft: f.verkauft,
                                        verkaufsdatum: f.verkaufsdatum,
                                        farbe: f.farbe,
                                        kraftstoff: f.kraftstoff,
                                        kilometerstand: f.kilometerstand,
                                        vorbesitzer: f.vorbesitzer,
                                        bereifung: f.bereifung,
                                        tuev: f.tuev,
                                        notiz: f.notiz,
                                        fahrzeugKategorie: f.fahrzeugKategorie,
                                        karosserieform: f.karosserieform,
                                        getriebe: f.getriebe,
                                        leistungPS: f.leistungPS,
                                        ausstattungsmerkmale: f.ausstattungsmerkmale,
                                        unfallStatus: f.unfallStatus,
                                        istReserviert: f.istReserviert,
                                        reserviertAm: f.reserviertAm,
                                        reservierungAnrede: f.reservierungAnrede,
                                        reservierungVorname: f.reservierungVorname,
                                        reservierungNachname: f.reservierungNachname,
                                        reservierungStrasse: f.reservierungStrasse,
                                        reservierungPlz: f.reservierungPlz,
                                        reservierungOrt: f.reservierungOrt,
                                        reservierungTelefon: f.reservierungTelefon,
                                        reservierungEmail: f.reservierungEmail,
                                        reservierungGeburtsdatum: f.reservierungGeburtsdatum,
                                        reservierungAusweisnummer: f.reservierungAusweisnummer,
                                        reservierungKaufpreis: f.reservierungKaufpreis,
                                        reservierungNotiz: f.reservierungNotiz,
                                        istArchiviert: f.istArchiviert,
                                        archiviertAm: f.archiviertAm,
                                        archivGrund: f.archivGrund
                                    )

                                    modelContext.insert(fahrzeug)

                                    for b in f.bilder {
                                        let bild = FahrzeugBild(erstelltAm: b.erstelltAm, reihenfolge: b.reihenfolge, bildData: b.bildData, fahrzeug: fahrzeug)
                                        fahrzeug.bilder.append(bild)
                                        modelContext.insert(bild)
                                    }

                                    for d in f.dokumente {
                                        let dokument = FahrzeugDokument(
                                            erstelltAm: d.erstelltAm,
                                            reihenfolge: d.reihenfolge,
                                            typ: d.typ,
                                            dateiname: d.dateiname,
                                            dokumentData: d.dokumentData,
                                            fahrzeug: fahrzeug
                                        )
                                        fahrzeug.dokumente.append(dokument)
                                        modelContext.insert(dokument)
                                    }
                                }
                            }
                        }

                        private struct NotfallBackupDocument: FileDocument {
                            static var readableContentTypes: [UTType] { [.json] }
                            var data: Data

                            init(data: Data) {
                                self.data = data
                            }

                            init(configuration: ReadConfiguration) throws {
                                data = configuration.file.regularFileContents ?? Data()
                            }

                            func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
                                FileWrapper(regularFileWithContents: data)
                            }
                        }

                        private struct NotfallBackupPaket: Codable {
                            let erstelltAm: Date
                            let appVersion: String
                            let fahrzeuge: [NotfallBackupFahrzeug]
                            let warenbewegungen: [NotfallBackupWarenbewegung]
                            let einkaufsEintraege: [NotfallBackupEinkaufsEintrag]
                            let einstellungen: [NotfallBackupEinstellung]
                            let benutzer: [NotfallBackupBenutzer]

                            enum CodingKeys: String, CodingKey {
                                case erstelltAm
                                case appVersion
                                case fahrzeuge
                                case warenbewegungen
                                case einkaufsEintraege
                                case einstellungen
                                case benutzer
                            }

                            init(erstelltAm: Date, appVersion: String, fahrzeuge: [NotfallBackupFahrzeug], warenbewegungen: [NotfallBackupWarenbewegung], einkaufsEintraege: [NotfallBackupEinkaufsEintrag], einstellungen: [NotfallBackupEinstellung], benutzer: [NotfallBackupBenutzer]) {
                                self.erstelltAm = erstelltAm
                                self.appVersion = appVersion
                                self.fahrzeuge = fahrzeuge
                                self.warenbewegungen = warenbewegungen
                                self.einkaufsEintraege = einkaufsEintraege
                                self.einstellungen = einstellungen
                                self.benutzer = benutzer
                            }

                            init(from decoder: Decoder) throws {
                                let container = try decoder.container(keyedBy: CodingKeys.self)
                                erstelltAm = try container.decodeIfPresent(Date.self, forKey: .erstelltAm) ?? Date()
                                appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion) ?? "1.0"
                                fahrzeuge = try container.decodeIfPresent([NotfallBackupFahrzeug].self, forKey: .fahrzeuge) ?? []
                                warenbewegungen = try container.decodeIfPresent([NotfallBackupWarenbewegung].self, forKey: .warenbewegungen) ?? []
                                einkaufsEintraege = try container.decodeIfPresent([NotfallBackupEinkaufsEintrag].self, forKey: .einkaufsEintraege) ?? []
                                einstellungen = try container.decodeIfPresent([NotfallBackupEinstellung].self, forKey: .einstellungen) ?? []
                                benutzer = try container.decodeIfPresent([NotfallBackupBenutzer].self, forKey: .benutzer) ?? []
                            }
                        }

                        private struct NotfallBackupBenutzer: Codable {
                            let email: String
                            let rolle: String
                            let freigabeCode: String
                            let istAktiv: Bool
                            let erstelltAm: Date
                            let zuletztFreigeschaltetAm: Date?
                        }

                        private struct NotfallBackupFahrzeug: Codable {
                            let erstelltAm: Date
                            let fahrzeugNummer: Int
                            let briefNummer: String
                            let marke: String
                            let d1Typ: String
                            let modell: String
                            let hsn: String
                            let tsn: String
                            let baujahr: Int
                            let fahrgestellnummer: String
                            let hubraumCCM: String
                            let standort: String
                            let einkaufspreis: Double
                            let verkaufspreis: Double?
                            let verkauft: Bool
                            let verkaufsdatum: Date?
                            let farbe: String
                            let kraftstoff: String
                            let kilometerstand: Int
                            let vorbesitzer: String
                            let bereifung: String
                            let tuev: String
                            let notiz: String
                            let fahrzeugKategorie: String
                            let karosserieform: String
                            let getriebe: String
                            let leistungPS: Int
                            let ausstattungsmerkmale: String
                            let unfallStatus: String?
                            let istReserviert: Bool
                            let reserviertAm: Date?
                            let reservierungAnrede: String
                            let reservierungVorname: String
                            let reservierungNachname: String
                            let reservierungStrasse: String
                            let reservierungPlz: String
                            let reservierungOrt: String
                            let reservierungTelefon: String
                            let reservierungEmail: String
                            let reservierungGeburtsdatum: Date?
                            let reservierungAusweisnummer: String
                            let reservierungKaufpreis: Double?
                            let reservierungNotiz: String
                            let istArchiviert: Bool
                            let archiviertAm: Date?
                            let archivGrund: String
                            let bilder: [NotfallBackupBild]
                            let dokumente: [NotfallBackupDokument]
                        }

                        private struct NotfallBackupBild: Codable {
                            let erstelltAm: Date
                            let reihenfolge: Int
                            let bildData: Data
                        }

                        private struct NotfallBackupDokument: Codable {
                            let erstelltAm: Date
                            let reihenfolge: Int
                            let typ: String
                            let dateiname: String
                            let dokumentData: Data
                        }

                        private struct NotfallBackupWarenbewegung: Codable {
                            let datum: Date
                            let typ: String
                            let fahrzeugName: String
                            let fahrgestellnummer: String
                            let notiz: String
                        }

                        private struct NotfallBackupEinkaufsEintrag: Codable {
                            let titel: String
                            let menge: Int
                            let erledigt: Bool
                            let erstelltAm: Date
                        }

                        private struct NotfallBackupEinstellung: Codable {
                            let haendlerName: String
                            let standardStandort: String
                            let autohausRechtsform: String
                            let autohausLeitung: String
                            let autohausStrasse: String
                            let autohausPlz: String
                            let autohausOrt: String
                            let autohausLand: String
                            let autohausTelefon: String
                            let autohausMobil: String
                            let autohausFax: String
                            let autohausEmail: String
                            let autohausWebsite: String
                            let autohausSteuernummer: String
                            let autohausUstId: String
                            let autohausHandelsregister: String
                            let autohausRegistergericht: String
                            let autohausBankname: String
                            let autohausIban: String
                            let autohausBic: String
                            let autohausLogoData: Data?
                            let fahrzeugEingabeAbschnittReihenfolgeCSV: String
                            let hinweiseAktiv: Bool
                            let standardSortierung: String
                            let darstellung: String
                            let adminPin: String
                            let adminModusAktiv: Bool
                            let standardKategorie: String
                            let standardKarosserieform: String
                            let standardGetriebe: String
                            let benutzerRolle: String
                            let adminEmail: String
                            let istErststartAbgeschlossen: Bool
                            let cloudFreigegebenAufDiesemGeraet: Bool
                            let geraetFreigeschaltet: Bool
                            let benutzerEmailLokal: String
                            let offenerFreigabeCode: String
                            let offenerFreigabeEmail: String
                            let offenerFreigabeRolle: String
                            let letzteSyncAm: Date?
                            let autoSyncAktiv: Bool

                            enum CodingKeys: String, CodingKey {
                                case haendlerName
                                case standardStandort
                                case autohausRechtsform
                                case autohausLeitung
                                case autohausStrasse
                                case autohausPlz
                                case autohausOrt
                                case autohausLand
                                case autohausTelefon
                                case autohausMobil
                                case autohausFax
                                case autohausEmail
                                case autohausWebsite
                                case autohausSteuernummer
                                case autohausUstId
                                case autohausHandelsregister
                                case autohausRegistergericht
                                case autohausBankname
                                case autohausIban
                                case autohausBic
                                case autohausLogoData
                                case fahrzeugEingabeAbschnittReihenfolgeCSV
                                case hinweiseAktiv
                                case standardSortierung
                                case darstellung
                                case adminPin
                                case adminModusAktiv
                                case standardKategorie
                                case standardKarosserieform
                                case standardGetriebe
                                case benutzerRolle
                                case adminEmail
                                case istErststartAbgeschlossen
                                case cloudFreigegebenAufDiesemGeraet
                                case geraetFreigeschaltet
                                case benutzerEmailLokal
                                case offenerFreigabeCode
                                case offenerFreigabeEmail
                                case offenerFreigabeRolle
                                case letzteSyncAm
                                case autoSyncAktiv
                            }

                            init(
                                haendlerName: String,
                                standardStandort: String,
                                autohausRechtsform: String,
                                autohausLeitung: String,
                                autohausStrasse: String,
                                autohausPlz: String,
                                autohausOrt: String,
                                autohausLand: String,
                                autohausTelefon: String,
                                autohausMobil: String,
                                autohausFax: String,
                                autohausEmail: String,
                                autohausWebsite: String,
                                autohausSteuernummer: String,
                                autohausUstId: String,
                                autohausHandelsregister: String,
                                autohausRegistergericht: String,
                                autohausBankname: String,
                                autohausIban: String,
                                autohausBic: String,
                                autohausLogoData: Data?,
                                fahrzeugEingabeAbschnittReihenfolgeCSV: String,
                                hinweiseAktiv: Bool,
                                standardSortierung: String,
                                darstellung: String,
                                adminPin: String,
                                adminModusAktiv: Bool,
                                standardKategorie: String,
                                standardKarosserieform: String,
                                standardGetriebe: String,
                                benutzerRolle: String,
                                adminEmail: String,
                                istErststartAbgeschlossen: Bool,
                                cloudFreigegebenAufDiesemGeraet: Bool,
                                geraetFreigeschaltet: Bool,
                                benutzerEmailLokal: String,
                                offenerFreigabeCode: String,
                                offenerFreigabeEmail: String,
                                offenerFreigabeRolle: String,
                                letzteSyncAm: Date?,
                                autoSyncAktiv: Bool
                            ) {
                                self.haendlerName = haendlerName
                                self.standardStandort = standardStandort
                                self.autohausRechtsform = autohausRechtsform
                                self.autohausLeitung = autohausLeitung
                                self.autohausStrasse = autohausStrasse
                                self.autohausPlz = autohausPlz
                                self.autohausOrt = autohausOrt
                                self.autohausLand = autohausLand
                                self.autohausTelefon = autohausTelefon
                                self.autohausMobil = autohausMobil
                                self.autohausFax = autohausFax
                                self.autohausEmail = autohausEmail
                                self.autohausWebsite = autohausWebsite
                                self.autohausSteuernummer = autohausSteuernummer
                                self.autohausUstId = autohausUstId
                                self.autohausHandelsregister = autohausHandelsregister
                                self.autohausRegistergericht = autohausRegistergericht
                                self.autohausBankname = autohausBankname
                                self.autohausIban = autohausIban
                                self.autohausBic = autohausBic
                                self.autohausLogoData = autohausLogoData
                                self.fahrzeugEingabeAbschnittReihenfolgeCSV = fahrzeugEingabeAbschnittReihenfolgeCSV
                                self.hinweiseAktiv = hinweiseAktiv
                                self.standardSortierung = standardSortierung
                                self.darstellung = darstellung
                                self.adminPin = adminPin
                                self.adminModusAktiv = adminModusAktiv
                                self.standardKategorie = standardKategorie
                                self.standardKarosserieform = standardKarosserieform
                                self.standardGetriebe = standardGetriebe
                                self.benutzerRolle = benutzerRolle
                                self.adminEmail = adminEmail
                                self.istErststartAbgeschlossen = istErststartAbgeschlossen
                                self.cloudFreigegebenAufDiesemGeraet = cloudFreigegebenAufDiesemGeraet
                                self.geraetFreigeschaltet = geraetFreigeschaltet
                                self.benutzerEmailLokal = benutzerEmailLokal
                                self.offenerFreigabeCode = offenerFreigabeCode
                                self.offenerFreigabeEmail = offenerFreigabeEmail
                                self.offenerFreigabeRolle = offenerFreigabeRolle
                                self.letzteSyncAm = letzteSyncAm
                                self.autoSyncAktiv = autoSyncAktiv
                            }

                            init(from decoder: Decoder) throws {
                                let c = try decoder.container(keyedBy: CodingKeys.self)
                                haendlerName = try c.decodeIfPresent(String.self, forKey: .haendlerName) ?? "Mein Autohaus"
                                standardStandort = try c.decodeIfPresent(String.self, forKey: .standardStandort) ?? "Hauptplatz"
                                autohausRechtsform = try c.decodeIfPresent(String.self, forKey: .autohausRechtsform) ?? "GmbH"
                                autohausLeitung = try c.decodeIfPresent(String.self, forKey: .autohausLeitung) ?? ""
                                autohausStrasse = try c.decodeIfPresent(String.self, forKey: .autohausStrasse) ?? ""
                                autohausPlz = try c.decodeIfPresent(String.self, forKey: .autohausPlz) ?? ""
                                autohausOrt = try c.decodeIfPresent(String.self, forKey: .autohausOrt) ?? ""
                                autohausLand = try c.decodeIfPresent(String.self, forKey: .autohausLand) ?? "Deutschland"
                                autohausTelefon = try c.decodeIfPresent(String.self, forKey: .autohausTelefon) ?? ""
                                autohausMobil = try c.decodeIfPresent(String.self, forKey: .autohausMobil) ?? ""
                                autohausFax = try c.decodeIfPresent(String.self, forKey: .autohausFax) ?? ""
                                autohausEmail = try c.decodeIfPresent(String.self, forKey: .autohausEmail) ?? ""
                                autohausWebsite = try c.decodeIfPresent(String.self, forKey: .autohausWebsite) ?? ""
                                autohausSteuernummer = try c.decodeIfPresent(String.self, forKey: .autohausSteuernummer) ?? ""
                                autohausUstId = try c.decodeIfPresent(String.self, forKey: .autohausUstId) ?? ""
                                autohausHandelsregister = try c.decodeIfPresent(String.self, forKey: .autohausHandelsregister) ?? ""
                                autohausRegistergericht = try c.decodeIfPresent(String.self, forKey: .autohausRegistergericht) ?? ""
                                autohausBankname = try c.decodeIfPresent(String.self, forKey: .autohausBankname) ?? ""
                                autohausIban = try c.decodeIfPresent(String.self, forKey: .autohausIban) ?? ""
                                autohausBic = try c.decodeIfPresent(String.self, forKey: .autohausBic) ?? ""
                                autohausLogoData = try c.decodeIfPresent(Data.self, forKey: .autohausLogoData)
                                fahrzeugEingabeAbschnittReihenfolgeCSV = try c.decodeIfPresent(String.self, forKey: .fahrzeugEingabeAbschnittReihenfolgeCSV) ?? ""
                                hinweiseAktiv = try c.decodeIfPresent(Bool.self, forKey: .hinweiseAktiv) ?? true
                                standardSortierung = try c.decodeIfPresent(String.self, forKey: .standardSortierung) ?? "neueste-zuerst"
                                darstellung = try c.decodeIfPresent(String.self, forKey: .darstellung) ?? "system"
                                adminPin = try c.decodeIfPresent(String.self, forKey: .adminPin) ?? "1234"
                                adminModusAktiv = try c.decodeIfPresent(Bool.self, forKey: .adminModusAktiv) ?? false
                                standardKategorie = try c.decodeIfPresent(String.self, forKey: .standardKategorie) ?? "Gebrauchtwagen"
                                standardKarosserieform = try c.decodeIfPresent(String.self, forKey: .standardKarosserieform) ?? "SUV/Gelaendewagen/Pickup"
                                standardGetriebe = try c.decodeIfPresent(String.self, forKey: .standardGetriebe) ?? "Automatik"
                                benutzerRolle = try c.decodeIfPresent(String.self, forKey: .benutzerRolle) ?? SupabaseBenutzerRollen.chef.rawValue
                                adminEmail = try c.decodeIfPresent(String.self, forKey: .adminEmail) ?? ""
                                istErststartAbgeschlossen = try c.decodeIfPresent(Bool.self, forKey: .istErststartAbgeschlossen) ?? false
                                cloudFreigegebenAufDiesemGeraet = try c.decodeIfPresent(Bool.self, forKey: .cloudFreigegebenAufDiesemGeraet) ?? false
                                geraetFreigeschaltet = try c.decodeIfPresent(Bool.self, forKey: .geraetFreigeschaltet) ?? false
                                benutzerEmailLokal = try c.decodeIfPresent(String.self, forKey: .benutzerEmailLokal) ?? ""
                                offenerFreigabeCode = try c.decodeIfPresent(String.self, forKey: .offenerFreigabeCode) ?? ""
                                offenerFreigabeEmail = try c.decodeIfPresent(String.self, forKey: .offenerFreigabeEmail) ?? ""
                                offenerFreigabeRolle = try c.decodeIfPresent(String.self, forKey: .offenerFreigabeRolle) ?? ""
                                letzteSyncAm = try c.decodeIfPresent(Date.self, forKey: .letzteSyncAm)
                                autoSyncAktiv = try c.decodeIfPresent(Bool.self, forKey: .autoSyncAktiv) ?? true
                            }
                        }

                        struct EinstellungenUeberView: View {
                            var body: some View {
                                ScrollView {
                                    VStack(spacing: 18) {
                                        EinstellungenHeroCard(
                                            title: "Ueber",
                                            subtitle: "Kurzer Ueberblick ueber die App und den aktuellen Ausbauzustand.",
                                            systemImage: "info.circle.fill",
                                            gradientColors: [AppTheme.accentTeal, AppTheme.accentAmber]
                                        )

                                        EinstellungenAbschnittKarte(title: "App", subtitle: "Produktprofil", systemImage: "car.2.fill", tint: AppTheme.accentTeal) {
                                            VStack(alignment: .leading, spacing: 8) {
                                                Text("Auto Assistenz 2.0")
                                                    .font(.headline.weight(.bold))
                                                Text("Fahrzeugverwaltung fuer kleine Autohaendler")
                                                    .foregroundStyle(.secondary)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        }

                                        EinstellungenAbschnittKarte(title: "Status", subtitle: "Was bereits erweitert wurde", systemImage: "checkmark.seal.fill", tint: AppTheme.accentAmber) {
                                            EinstellungenInfoLeiste(text: "Archiv, Kategorien, Ausstattung, Cloud-Test und Admin-Funktionen wurden bereits fahrzeugspezifisch erweitert.", tint: AppTheme.accentAmber)
                                        }
                                    }
                                    .padding()
                                }
                                .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
                                .navigationTitle("Ueber")
                                .navigationBarTitleDisplayMode(.inline)
                            }
                        }

                        struct HilfeView: View {
                            private let schnellstartSchritte = [
                                "Autos Eingang oeffnen und neues Fahrzeug anlegen.",
                                "Fahrzeugdaten, Kategorien und Ausstattung erfassen.",
                                "Fotos per Kamera oder Galerie hinzufuegen.",
                                "Fahrzeuge im Bestand pflegen und bei Bedarf archivieren.",
                                "Archivierte Fahrzeuge nur als Admin endgueltig loeschen.",
                            ]

                            private let tipps = [
                                "Die erste hinterlegte Aufnahme erscheint automatisch als Vorschaubild.",
                                "Kategorien und Ausstattungen sind an mobile.de angelehnt.",
                                "Standardwerte fuer neue Fahrzeuge findest du in Einstellungen > Eingabemasken.",
                            ]

                            var body: some View {
                                ScrollView {
                                    VStack(spacing: 18) {
                                        EinstellungenHeroCard(
                                            title: "Hilfe",
                                            subtitle: "Schneller Einstieg und die wichtigsten Hinweise fuer den taeglichen Ablauf.",
                                            systemImage: "questionmark.circle.fill",
                                            gradientColors: [AppTheme.primaryBlue, AppTheme.accentAmber]
                                        )

                                        EinstellungenAbschnittKarte(title: "Schnellstart", subtitle: "So kommst du direkt ins Arbeiten", systemImage: "bolt.fill", tint: AppTheme.primaryBlue) {
                                            VStack(alignment: .leading, spacing: 10) {
                                                ForEach(Array(schnellstartSchritte.enumerated()), id: \.offset) { index, schritt in
                                                    HStack(alignment: .top, spacing: 10) {
                                                        Text("\(index + 1)")
                                                            .font(.caption.weight(.bold))
                                                            .foregroundStyle(.white)
                                                            .frame(width: 24, height: 24)
                                                            .background(AppTheme.primaryBlue)
                                                            .clipShape(Circle())
                                                        Text(schritt)
                                                            .font(.subheadline)
                                                            .foregroundStyle(.primary)
                                                        Spacer(minLength: 0)
                                                    }
                                                }
                                            }
                                        }

                                        EinstellungenAbschnittKarte(title: "Tipps", subtitle: "Kleine Hinweise fuer den Alltag", systemImage: "sparkles", tint: AppTheme.accentAmber) {
                                            VStack(alignment: .leading, spacing: 10) {
                                                ForEach(tipps, id: \.self) { tipp in
                                                    EinstellungenInfoLeiste(text: tipp, tint: AppTheme.accentAmber)
                                                }
                                            }
                                        }
                                    }
                                    .padding()
                                }
                                .background(EinstellungenSeitenHintergrund().ignoresSafeArea())
                                .navigationTitle("Hilfe")
                                .navigationBarTitleDisplayMode(.inline)
                            }
                        }

                        struct ImageCaptureView: View {
                            @Binding var bildData: Data?
                            @Environment(\.dismiss) var dismiss

                            var body: some View {
                                FahrzeugCameraView(bildData: $bildData)
                                    .ignoresSafeArea()
                                    .toolbar {
                                        ToolbarItem(placement: .topBarLeading) {
                                            Button("Abbrechen") {
                                                dismiss()
                                            }
                                        }
                                    }
                            }
                        }

                        struct FahrzeugCameraView: UIViewControllerRepresentable {
                            @Binding var bildData: Data?

                            func makeUIViewController(context: Context) -> UIImagePickerController {
                                let picker = UIImagePickerController()
                                picker.sourceType = .camera
                                picker.allowsEditing = true
                                picker.delegate = context.coordinator
                                return picker
                            }

                            func updateUIViewController(_: UIImagePickerController, context _: Context) {}

                            func makeCoordinator() -> Coordinator {
                                Coordinator(bildData: $bildData)
                            }

                            class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
                                let bildData: Binding<Data?>

                                init(bildData: Binding<Data?>) {
                                    self.bildData = bildData
                                }

                                func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
                                    if let image = info[.editedImage] as? UIImage ?? info[.originalImage] as? UIImage {
                                        bildData.wrappedValue = image.jpegData(compressionQuality: 0.8)
                                    }
                                    picker.dismiss(animated: true)
                                }

                                func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
                                    picker.dismiss(animated: true)
                                }
                            }
                        }

struct FahrzeugImagePickerView: UIViewControllerRepresentable {
    @Binding var bildDaten: [Data]
    let maxSelection: Int
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = max(1, maxSelection)
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: PHPickerViewController, context _: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let parent: FahrzeugImagePickerView

        init(_ parent: FahrzeugImagePickerView) {
            self.parent = parent
        }

        func picker(_: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let gueltigeProvider = results.map(\.itemProvider).filter { $0.canLoadObject(ofClass: UIImage.self) }
            guard !gueltigeProvider.isEmpty else {
                parent.dismiss()
                return
            }

            let gruppe = DispatchGroup()
            let lock = NSLock()
            var geladeneBilder: [Data] = []

            for itemProvider in gueltigeProvider.prefix(parent.maxSelection) {
                gruppe.enter()
                itemProvider.loadObject(ofClass: UIImage.self) { image, _ in
                    defer { gruppe.leave() }
                    if let image = image as? UIImage,
                       let daten = image.jpegData(compressionQuality: 0.8) {
                        lock.lock()
                        geladeneBilder.append(daten)
                        lock.unlock()
                    }
                }
            }

            gruppe.notify(queue: .main) { [weak self] in
                self?.parent.bildDaten = geladeneBilder
                self?.parent.dismiss()
            }
        }
    }
}

struct DokumentenScannerView: UIViewControllerRepresentable {
    @Binding var pdfData: Data?
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let vc = VNDocumentCameraViewController()
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_: VNDocumentCameraViewController, context _: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        private let parent: DokumentenScannerView

        init(_ parent: DokumentenScannerView) {
            self.parent = parent
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            parent.dismiss()
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError _: Error) {
            parent.dismiss()
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            let pdfSeite = CGRect(x: 0, y: 0, width: 595, height: 842)
            let pdfRenderer = UIGraphicsPDFRenderer(bounds: pdfSeite)
            let daten = pdfRenderer.pdfData { context in
                for index in 0 ..< scan.pageCount {
                    context.beginPage()
                    let bild = scan.imageOfPage(at: index)
                    let zeichnen = aspectFitRectStatic(for: bild.size, in: pdfSeite.insetBy(dx: 22, dy: 22))
                    bild.draw(in: zeichnen)
                }
            }

            parent.pdfData = daten
            parent.dismiss()
        }

        private func aspectFitRectStatic(for groesse: CGSize, in container: CGRect) -> CGRect {
            guard groesse.width > 0, groesse.height > 0 else { return container }
            let faktor = min(container.width / groesse.width, container.height / groesse.height)
            let breite = groesse.width * faktor
            let hoehe = groesse.height * faktor
            let x = container.midX - breite / 2
            let y = container.midY - hoehe / 2
            return CGRect(x: x, y: y, width: breite, height: hoehe)
        }
    }
}

struct DokumentVorschauSheet: View {
    let eintrag: DokumentVorschauEintrag
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if eintrag.istPDF {
                    PDFDokumentView(pdfData: eintrag.data)
                } else if let image = UIImage(data: eintrag.data) {
                    GeometryReader { geo in
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .background(Color.black.opacity(0.9))
                    }
                } else {
                    ContentUnavailableView("Vorschau nicht verfuegbar", systemImage: "doc")
                }
            }
            .navigationTitle(eintrag.titel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Fertig") { dismiss() }
                }
            }
        }
    }
}

struct PDFDokumentView: UIViewRepresentable {
    let pdfData: Data

    func makeUIView(context _: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .systemBackground
        view.document = PDFDocument(data: pdfData)
        return view
    }

    func updateUIView(_ uiView: PDFView, context _: Context) {
        if uiView.document == nil {
            uiView.document = PDFDocument(data: pdfData)
        }
    }
}

struct KFZBriefDokumentenScannerView: UIViewControllerRepresentable {
    @Binding var scanBild: UIImage?
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let vc = VNDocumentCameraViewController()
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_: VNDocumentCameraViewController, context _: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        private let parent: KFZBriefDokumentenScannerView

        init(_ parent: KFZBriefDokumentenScannerView) {
            self.parent = parent
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            parent.dismiss()
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError _: Error) {
            parent.dismiss()
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            guard scan.pageCount > 0 else {
                parent.dismiss()
                return
            }
            parent.scanBild = scan.imageOfPage(at: 0)
            parent.dismiss()
        }
    }
}

// MARK: - KFZ Brief OCR

struct KFZBriefDaten: Identifiable {
    let id = UUID()
    var briefNummer: String = ""
    var marke: String = ""
    var d1Typ: String = ""
    var modell: String = ""
    var hsn: String = ""
    var tsn: String = ""
    var karosserieform: String = ""
    var baujahr: String = ""
    var fahrgestellnummer: String = ""
    var farbe: String = ""
    var hubraumCCM: String = ""
    var kraftstoff: String = ""
    var leistungPS: String = ""

    var hatDaten: Bool {
        !marke.isEmpty || !modell.isEmpty || !baujahr.isEmpty || !fahrgestellnummer.isEmpty
    }

    var feldAnzahl: Int {
        var count = 0
        if !briefNummer.isEmpty { count += 1 }
        if !marke.isEmpty { count += 1 }
        if !d1Typ.isEmpty { count += 1 }
        if !modell.isEmpty { count += 1 }
        if !hsn.isEmpty { count += 1 }
        if !tsn.isEmpty { count += 1 }
        if !karosserieform.isEmpty { count += 1 }
        if !baujahr.isEmpty { count += 1 }
        if !fahrgestellnummer.isEmpty { count += 1 }
        if !farbe.isEmpty { count += 1 }
        if !hubraumCCM.isEmpty { count += 1 }
        if !kraftstoff.isEmpty { count += 1 }
        if !leistungPS.isEmpty { count += 1 }
        return count
    }
}

private struct KFZBriefFeldDefinition: Codable, Identifiable {
    let id: String
    let titel: String
    let x: CGFloat
    let y: CGFloat
    let w: CGFloat
    let h: CGFloat
}

private struct KFZBriefFeldOffset: Codable {
    var dx: Double
    var dy: Double

    var dw: Double
    var dh: Double

    init(dx: Double = 0, dy: Double = 0, dw: Double = 0, dh: Double = 0) {
        self.dx = dx
        self.dy = dy
        self.dw = dw
        self.dh = dh
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dx = try container.decodeIfPresent(Double.self, forKey: .dx) ?? 0
        dy = try container.decodeIfPresent(Double.self, forKey: .dy) ?? 0
        dw = try container.decodeIfPresent(Double.self, forKey: .dw) ?? 0
        dh = try container.decodeIfPresent(Double.self, forKey: .dh) ?? 0
    }
}

private struct KFZBriefReferenzDaten: Codable {
    var x: Double
    var y: Double
    var x2: Double
    var y2: Double
    var x3: Double
    var y3: Double
    var x4: Double
    var y4: Double
    var winkel: Double

    private enum CodingKeys: String, CodingKey {
        case x, y, x2, y2, x3, y3, x4, y4, winkel
    }

    init(x: Double, y: Double, x2: Double, y2: Double, x3: Double, y3: Double, x4: Double, y4: Double, winkel: Double) {
        self.x = x
        self.y = y
        self.x2 = x2
        self.y2 = y2
        self.x3 = x3
        self.y3 = y3
        self.x4 = x4
        self.y4 = y4
        self.winkel = winkel
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        x = try container.decodeIfPresent(Double.self, forKey: .x) ?? 0.165
        y = try container.decodeIfPresent(Double.self, forKey: .y) ?? 0.112
        x2 = try container.decodeIfPresent(Double.self, forKey: .x2) ?? 0.95
        y2 = try container.decodeIfPresent(Double.self, forKey: .y2) ?? 0.90
        x3 = try container.decodeIfPresent(Double.self, forKey: .x3) ?? x2
        y3 = try container.decodeIfPresent(Double.self, forKey: .y3) ?? y
        x4 = try container.decodeIfPresent(Double.self, forKey: .x4) ?? x
        y4 = try container.decodeIfPresent(Double.self, forKey: .y4) ?? y2
        winkel = try container.decodeIfPresent(Double.self, forKey: .winkel) ?? 0
    }
}

private enum KFZBriefReferenzKalibrierung {
    private static let defaultsKey = "kfzbrief.referenz.v1"

    static func current() -> KFZBriefReferenzDaten {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(KFZBriefReferenzDaten.self, from: data) {
            return decoded
        }
        return KFZBriefReferenzDaten(x: 0.165, y: 0.112, x2: 0.95, y2: 0.90, x3: 0.95, y3: 0.112, x4: 0.165, y4: 0.90, winkel: 0)
    }

    static func save(x: Double, y: Double, x2: Double, y2: Double, x3: Double, y3: Double, x4: Double, y4: Double, winkel: Double) {
        let daten = KFZBriefReferenzDaten(x: x, y: y, x2: x2, y2: y2, x3: x3, y3: y3, x4: x4, y4: y4, winkel: winkel)
        guard let encoded = try? JSONEncoder().encode(daten) else { return }
        UserDefaults.standard.set(encoded, forKey: defaultsKey)
    }

    static func reset() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }
}

private enum KFZBriefKalibrierung {
    private static let defaultsKey = "kfzbrief.feld.offsets.v2"

    static let basisFelder: [KFZBriefFeldDefinition] = [
        KFZBriefFeldDefinition(id: "brief", titel: "Brief-Nr.", x: 0.03, y: 0.025, w: 0.14, h: 0.028),
        KFZBriefFeldDefinition(id: "marke", titel: "D.1", x: 0.165, y: 0.112, w: 0.15, h: 0.032),
        KFZBriefFeldDefinition(id: "typ", titel: "Typ", x: 0.165, y: 0.155, w: 0.11, h: 0.031),
        KFZBriefFeldDefinition(id: "modell", titel: "D.3", x: 0.165, y: 0.236, w: 0.145, h: 0.033),
        KFZBriefFeldDefinition(id: "hsn", titel: "2.1", x: 0.125, y: 0.325, w: 0.105, h: 0.031),
        KFZBriefFeldDefinition(id: "tsn", titel: "2.2", x: 0.47, y: 0.322, w: 0.18, h: 0.031),
        KFZBriefFeldDefinition(id: "fin", titel: "FIN", x: 0.165, y: 0.355, w: 0.34, h: 0.033),
        KFZBriefFeldDefinition(id: "karosserie", titel: "5 Karosserie", x: 0.16, y: 0.435, w: 0.31, h: 0.034),
        KFZBriefFeldDefinition(id: "farbe", titel: "R Farbe", x: 0.16, y: 0.50, w: 0.32, h: 0.034),
        KFZBriefFeldDefinition(id: "hubraum", titel: "P.1 Hubraum", x: 0.16, y: 0.56, w: 0.14, h: 0.034),
        KFZBriefFeldDefinition(id: "leistung", titel: "P.2", x: 0.62, y: 0.525, w: 0.17, h: 0.034),
        KFZBriefFeldDefinition(id: "kraftstoff", titel: "P.3", x: 0.125, y: 0.53, w: 0.14, h: 0.031),
        KFZBriefFeldDefinition(id: "erstzulassung", titel: "6 Erstzul.", x: 0.74, y: 0.59, w: 0.18, h: 0.034),
    ]

    static func resolvedFelder() -> [KFZBriefFeldDefinition] {
        let offsets = loadOffsets()
        guard let referenzBasis = basisFelder.first(where: { $0.id == "marke" }) else {
            return basisFelder
        }

        let referenz = KFZBriefReferenzKalibrierung.current()
        let referenzOffset = offsets["marke"] ?? KFZBriefFeldOffset()
        let referenzX = clampCGFloat(CGFloat(referenz.x) + CGFloat(referenzOffset.dx), 0, 1 - referenzBasis.w)
        let referenzY = clampCGFloat(CGFloat(referenz.y) + CGFloat(referenzOffset.dy), 0, 1 - referenzBasis.h)

        return basisFelder.map { basis in
            let o = offsets[basis.id] ?? KFZBriefFeldOffset()

            let nw = clampCGFloat(basis.w + CGFloat(o.dw), 0.02, 0.95)
            let nh = clampCGFloat(basis.h + CGFloat(o.dh), 0.02, 0.95)

            let relX = basis.x - referenzBasis.x
            let relY = basis.y - referenzBasis.y

            var nx = referenzX + relX
            var ny = referenzY + relY

            if basis.id != "marke" {
                nx += CGFloat(o.dx)
                ny += CGFloat(o.dy)
            }

            nx = clampCGFloat(nx, 0, 1 - nw)
            ny = clampCGFloat(ny, 0, 1 - nh)

            return KFZBriefFeldDefinition(id: basis.id, titel: basis.titel, x: nx, y: ny, w: nw, h: nh)
        }
    }

    static func offset(for feldID: String) -> KFZBriefFeldOffset {
        loadOffsets()[feldID] ?? KFZBriefFeldOffset(dx: 0, dy: 0)
    }

    static func setOffset(feldID: String, dx: Double, dy: Double, dw: Double, dh: Double) {
        var offsets = loadOffsets()
        offsets[feldID] = KFZBriefFeldOffset(dx: dx, dy: dy, dw: dw, dh: dh)
        saveOffsets(offsets)
    }

    static func resetOffset(feldID: String) {
        var offsets = loadOffsets()
        offsets.removeValue(forKey: feldID)
        saveOffsets(offsets)
    }

    static func resetAll() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    static func exportJSON() -> String? {
        let offsets = loadOffsets()
        guard let data = try? JSONEncoder().encode(offsets),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    static func importJSON(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: KFZBriefFeldOffset].self, from: data) else { return false }
        saveOffsets(decoded)
        return true
    }

    private static func loadOffsets() -> [String: KFZBriefFeldOffset] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([String: KFZBriefFeldOffset].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func saveOffsets(_ offsets: [String: KFZBriefFeldOffset]) {
        guard let data = try? JSONEncoder().encode(offsets) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}

enum KFZBriefParser {
    static func parse(from bild: UIImage) async -> KFZBriefDaten {
        guard let cgImage = bild.cgImage else { return KFZBriefDaten() }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                // Zwei OCR-Pässe kombinieren: ohne und mit Sprachkorrektur.
                // Das reduziert Ausreißer bei einzelnen Feldern deutlich.
                let paesse = [
                    erkenneText(cgImage: cgImage, usesLanguageCorrection: false),
                    erkenneText(cgImage: cgImage, usesLanguageCorrection: true)
                ]
                let direkteFelder = erkenneDirekteFelder(cgImage: cgImage)

                var kandidaten: [KFZBriefDaten] = []
                for pass in paesse where !pass.zeilen.isEmpty {
                    let primaerZeilen = pass.zeilenLinks.isEmpty ? pass.zeilen : pass.zeilenLinks
                    var daten = parseZeilen(primaerZeilen)
                    daten = kombiniere(daten, mit: parseZeilen(pass.zeilen))
                    if daten.briefNummer.isEmpty,
                       let bn = extrahiereBriefNummer(aus: pass.topLinksZeilen + pass.zeilen) {
                        daten.briefNummer = bn
                    }
                    kandidaten.append(daten)
                }

                guard var bestes = kandidaten.max(by: { bewertung($0) < bewertung($1) }) else {
                    cont.resume(returning: direkteFelder)
                    return
                }

                for kandidat in kandidaten {
                    bestes = kombiniere(bestes, mit: kandidat)
                }
                bestes = kombiniereMitDirektfeldern(bestes, direkt: direkteFelder)

                // Qualitäts-Check: Falls < 10 von 13 Feldern, Nachbesserung mit kontrastverstärktem Bild
                if bestes.feldAnzahl < 10, let verbessertes = verbesserKontrast(cgImage) {
                    let nachpass = erkenneText(cgImage: verbessertes, usesLanguageCorrection: true)
                    let primaerZeilen = nachpass.zeilenLinks.isEmpty ? nachpass.zeilen : nachpass.zeilenLinks
                    var daten = parseZeilen(primaerZeilen)
                    daten = kombiniere(daten, mit: parseZeilen(nachpass.zeilen))
                    if daten.briefNummer.isEmpty,
                       let bn = extrahiereBriefNummer(aus: nachpass.topLinksZeilen + nachpass.zeilen) {
                        daten.briefNummer = bn
                    }
                    bestes = kombiniere(bestes, mit: daten)
                    bestes = kombiniereMitDirektfeldern(bestes, direkt: erkenneDirekteFelder(cgImage: verbessertes))
                }

                cont.resume(returning: bestes)
            }
        }
    }

    private struct OCRPass {
        let zeilen: [String]
        let zeilenLinks: [String]
        let topLinksZeilen: [String]
    }

    private struct FeldZone {
        let id: String
        let rect: CGRect
    }

    private static func erkenneText(cgImage: CGImage, usesLanguageCorrection: Bool) -> OCRPass {
        let anfrage = VNRecognizeTextRequest()
        anfrage.recognitionLevel = .accurate
        anfrage.recognitionLanguages = ["de-DE", "en-US"]
        anfrage.usesLanguageCorrection = usesLanguageCorrection
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([anfrage])

        let beobachtungen = anfrage.results ?? []
        let sortiertNachPos = beobachtungen.sorted { a, b in
            if abs(a.boundingBox.midY - b.boundingBox.midY) > 0.03 {
                return a.boundingBox.midY > b.boundingBox.midY
            }
            return a.boundingBox.midX < b.boundingBox.midX
        }

        let zeilen = sortiertNachPos.compactMap { beobachtung -> String? in
            let kandidaten = beobachtung.topCandidates(2).map(\.string)
            guard let erster = kandidaten.first else { return nil }
            if enthaeltKyrillisch(erster), let alt = kandidaten.dropFirst().first(where: { !enthaeltKyrillisch($0) }) {
                return alt
            }
            return erster
        }

        // Linke Spalte strikter begrenzen, damit rechte Randtexte D-Felder weniger verunreinigen.
        let zeilenLinks = sortiertNachPos.filter { $0.boundingBox.midX < 0.62 }.compactMap { beobachtung -> String? in
            let kandidaten = beobachtung.topCandidates(2).map(\.string)
            guard let erster = kandidaten.first else { return nil }
            if enthaeltKyrillisch(erster), let alt = kandidaten.dropFirst().first(where: { !enthaeltKyrillisch($0) }) {
                return alt
            }
            return erster
        }

        let topLinksZeilen = beobachtungen
            .filter { $0.boundingBox.midY > 0.60 && $0.boundingBox.midX < 0.60 }
            .sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            .compactMap { $0.topCandidates(1).first?.string }

        return OCRPass(zeilen: zeilen, zeilenLinks: zeilenLinks, topLinksZeilen: topLinksZeilen)
    }

    private static func erkenneDirekteFelder(cgImage: CGImage) -> KFZBriefDaten {
        var daten = KFZBriefDaten()

        for zone in feldZonen() {
            let zeilen = erkennenTextInZone(cgImage: cgImage, zone: zone.rect, usesLanguageCorrection: false)
            let zeilenMitKorrektur = erkennenTextInZone(cgImage: cgImage, zone: zone.rect, usesLanguageCorrection: true)
            let kombiniert = (zeilen + zeilenMitKorrektur)
                .map { bereinigeFeldWert($0) }
                .filter { !$0.isEmpty }
                .reduce(into: [String]()) { result, element in
                    if !result.contains(element) {
                        result.append(element)
                    }
                }
            let text = kombiniert.joined(separator: " ")

            switch zone.id {
            case "brief":
                if let wert = extrahiereBriefNummer(aus: kombiniert) { daten.briefNummer = wert }
            case "marke":
                if let wert = erkenneBekannteMarke(in: text) { daten.marke = wert.uppercased() }
            case "typ":
                if let wert = ersterRegexTreffer(in: text, muster: #"\b\d{3,5}[A-Z]{0,2}\b"#) { daten.d1Typ = wert }
            case "modell":
                if let wert = direkterModellWert(aus: kombiniert) { daten.modell = wert }
            case "hsn":
                if let wert = ersterRegexTreffer(in: text, muster: #"\b\d{4}\b"#) { daten.hsn = wert }
            case "tsn":
                if let wert = direkterTSNWert(aus: text) { daten.tsn = wert }
            case "fin":
                if let wert = extrahiereVIN(aus: text) { daten.fahrgestellnummer = wert }
            case "karosserie":
                if let wert = extrahiereKarosserieform(aus: kombiniert) { daten.karosserieform = wert }
            case "farbe":
                if let wert = extrahiereFarbeR(aus: kombiniert) { daten.farbe = wert }
            case "hubraum":
                if let wert = extrahiereHubraumCCM(aus: text, zeilen: kombiniert) { daten.hubraumCCM = wert }
            case "erstzulassung":
                if let wert = extrahiereErstzulassung(aus: kombiniert, volltext: text) { daten.baujahr = wert }
            case "kraftstoff":
                if let wert = extrahiereKraftstoff(aus: text) { daten.kraftstoff = wert }
            case "leistung":
                if let wert = extrahiereLeistungPS(aus: text, zeilen: kombiniert) { daten.leistungPS = wert }
            default:
                break
            }
        }

        return daten
    }

    private static func kombiniereMitDirektfeldern(_ basis: KFZBriefDaten, direkt: KFZBriefDaten) -> KFZBriefDaten {
        var result = basis

        if !direkt.briefNummer.isEmpty { result.briefNummer = direkt.briefNummer }
        if !direkt.marke.isEmpty { result.marke = direkt.marke }
        if !direkt.d1Typ.isEmpty, direkt.d1Typ != direkt.hsn { result.d1Typ = direkt.d1Typ }
        if !direkt.modell.isEmpty { result.modell = direkt.modell }
        if !direkt.hsn.isEmpty { result.hsn = direkt.hsn }
        if !direkt.tsn.isEmpty { result.tsn = direkt.tsn }
        if !direkt.fahrgestellnummer.isEmpty { result.fahrgestellnummer = direkt.fahrgestellnummer }
        if !direkt.karosserieform.isEmpty { result.karosserieform = direkt.karosserieform }
        if !direkt.farbe.isEmpty { result.farbe = direkt.farbe }
        if !direkt.hubraumCCM.isEmpty { result.hubraumCCM = direkt.hubraumCCM }
        if !direkt.baujahr.isEmpty { result.baujahr = direkt.baujahr }
        if !direkt.kraftstoff.isEmpty { result.kraftstoff = direkt.kraftstoff }
        if !direkt.leistungPS.isEmpty { result.leistungPS = direkt.leistungPS }

        return result
    }

    private static func erkennenTextInZone(cgImage: CGImage, zone: CGRect, usesLanguageCorrection: Bool) -> [String] {
        guard let cropped = crop(cgImage: cgImage, normalizedZone: zone) else { return [] }
        let anfrage = VNRecognizeTextRequest()
        anfrage.recognitionLevel = .accurate
        anfrage.recognitionLanguages = ["de-DE", "en-US"]
        anfrage.usesLanguageCorrection = usesLanguageCorrection
        let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
        try? handler.perform([anfrage])

        return (anfrage.results ?? [])
            .sorted { a, b in
                if abs(a.boundingBox.midY - b.boundingBox.midY) > 0.03 {
                    return a.boundingBox.midY > b.boundingBox.midY
                }
                return a.boundingBox.midX < b.boundingBox.midX
            }
            .compactMap { $0.topCandidates(1).first?.string }
    }

    private static func crop(cgImage: CGImage, normalizedZone: CGRect) -> CGImage? {
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        var rect = CGRect(
            x: normalizedZone.minX * width,
            y: normalizedZone.minY * height,
            width: normalizedZone.width * width,
            height: normalizedZone.height * height
        ).integral

        rect = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard rect.width > 10, rect.height > 10 else { return nil }
        return cgImage.cropping(to: rect)
    }

    private static func direkterModellWert(aus zeilen: [String]) -> String? {
        let text = bereinigeFeldWert(zeilen.joined(separator: " "))
            .replacingOccurrences(of: #"\bD\s*\.?\s*3\b"#, with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\bHandelsbezeichnung(?:\(en\))?\b"#, with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard istPlausiblerFeldWert(text),
              !text.lowercased().contains("hersteller"),
              !text.lowercased().contains("kurzbezeichnung"),
              !text.lowercased().contains("handelsbezeichnung"),
              !text.lowercased().contains("fahrzeugklasse"),
              !text.lowercased().contains("zeugklasse"),
              !text.lowercased().contains("pers.bef"),
              !text.lowercased().contains("m1") else { return nil }

        if let erstesWort = text.split(separator: " ").map(String.init).first,
           erstesWort.count >= 4,
           erstesWort.range(of: #"^[A-Za-zÄÖÜäöü-]+$"#, options: .regularExpression) != nil {
            return erstesWort.uppercased()
        }

        return text.uppercased()
    }

    private static func direkterTSNWert(aus text: String) -> String? {
        if let regex = try? NSRegularExpression(pattern: #"\b([A-Z]{2,4})\s*\d{2,6}\b"#),
           let treffer = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let bereich = Range(treffer.range(at: 1), in: text) {
            let kandidat = normalisiereTSNAufDreiZeichen(String(text[bereich]))
            if kandidat.count == 3, kandidat != "ZU" { return kandidat }
        }

        if let regex = try? NSRegularExpression(pattern: #"\b[A-Z]{2,4}\b"#),
           let treffer = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let bereich = Range(treffer.range, in: text) {
            let kandidat = normalisiereTSNAufDreiZeichen(String(text[bereich]))
            let verbotene = ["ZU", "MIT", "COD", "PRU", "PRUF", "EIN"]
            if kandidat.count == 3, !verbotene.contains(kandidat) { return kandidat }
        }

        return nil
    }

    private static func feldZonen() -> [FeldZone] {
        KFZBriefKalibrierung.resolvedFelder().map {
            FeldZone(id: $0.id, rect: CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h))
        }
    }

    private static func bewertung(_ daten: KFZBriefDaten) -> Int {
        var score = 0
        if !daten.briefNummer.isEmpty { score += 2 }
        if !daten.marke.isEmpty { score += 1 }
        if !daten.d1Typ.isEmpty { score += 1 }
        if !daten.modell.isEmpty { score += 1 }
        if !daten.hsn.isEmpty { score += 1 }
        if !daten.tsn.isEmpty { score += 1 }
        if !daten.karosserieform.isEmpty { score += 1 }
        if !daten.baujahr.isEmpty { score += 1 }
        if !daten.fahrgestellnummer.isEmpty { score += 2 }
        if !daten.farbe.isEmpty { score += 1 }
        if !daten.hubraumCCM.isEmpty { score += 1 }
        if !daten.kraftstoff.isEmpty { score += 1 }
        if !daten.leistungPS.isEmpty { score += 1 }
        return score
    }

    private static func kombiniere(_ basis: KFZBriefDaten, mit kandidat: KFZBriefDaten) -> KFZBriefDaten {
        var result = basis

        result.briefNummer = kombiniereFeld(basis.briefNummer, kandidat.briefNummer)
        result.marke = kombiniereFeld(basis.marke, kandidat.marke)
        result.d1Typ = kombiniereFeld(basis.d1Typ, kandidat.d1Typ)
        result.modell = kombiniereFeld(basis.modell, kandidat.modell)
        result.hsn = kombiniereFeld(basis.hsn, kandidat.hsn)
        result.tsn = kombiniereFeld(basis.tsn, kandidat.tsn)
        result.karosserieform = kombiniereFeld(basis.karosserieform, kandidat.karosserieform)
        result.baujahr = kombiniereFeld(basis.baujahr, kandidat.baujahr)
        result.fahrgestellnummer = kombiniereFeld(basis.fahrgestellnummer, kandidat.fahrgestellnummer)
        result.farbe = kombiniereFeld(basis.farbe, kandidat.farbe)
        result.hubraumCCM = kombiniereFeld(basis.hubraumCCM, kandidat.hubraumCCM)
        result.kraftstoff = kombiniereFeld(basis.kraftstoff, kandidat.kraftstoff)
        result.leistungPS = kombiniereFeld(basis.leistungPS, kandidat.leistungPS)

        return result
    }

    private static func kombiniereFeld(_ links: String, _ rechts: String) -> String {
        let a = bereinigeFeldWert(links)
        let b = bereinigeFeldWert(rechts)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        if enthaeltKyrillisch(a), !enthaeltKyrillisch(b) { return b }
        if enthaeltKyrillisch(b), !enthaeltKyrillisch(a) { return a }
        return a.count >= b.count ? a : b
    }

    private static func enthaeltKyrillisch(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if (0x0400...0x04FF).contains(scalar.value) { return true }
        }
        return false
    }

    private static func verbesserKontrast(_ cgImage: CGImage) -> CGImage? {
        let context = CIContext()
        let ciImage = CIImage(cgImage: cgImage)
        
        // Kontrast erhöhen + Helligkeit anpassen
        let filter = CIFilter(name: "CIColorControls")
        filter?.setValue(ciImage, forKey: kCIInputImageKey)
        filter?.setValue(1.3, forKey: kCIInputContrastKey)  // Kontrast +30%
        filter?.setValue(0.05, forKey: kCIInputBrightnessKey)  // Helligkeit leicht erhöhen
        
        guard let output = filter?.outputImage,
              let result = context.createCGImage(output, from: output.extent) else {
            return nil
        }
        return result
    }


    static func parseZeilen(_ zeilen: [String]) -> KFZBriefDaten {
        var daten = KFZBriefDaten()
        let volltext = zeilen.joined(separator: "\n")

        if let vin = extrahiereVIN(aus: volltext) {
            daten.fahrgestellnummer = vin
        }
        if let baujahr = extrahiereErstzulassung(aus: zeilen, volltext: volltext) {
            daten.baujahr = baujahr
        }
        
        if let brief = extrahiereBriefNummer(aus: zeilen) {
            daten.briefNummer = brief
        }
        
        if let marke = extrahiereMarkeD1(aus: zeilen) {
            daten.marke = marke
        }
        if daten.marke.isEmpty, let fallbackMarke = extrahiereMarkeFallback(aus: volltext) {
            daten.marke = fallbackMarke
        }
        
        if let typ = extrahiereD1Typ(aus: zeilen) {
            daten.d1Typ = typ
        }
        
        if let modell = extrahiereHandelsbezeichnungD3(aus: zeilen) {
            daten.modell = modell
        }
        
        let hsnTsn = extrahiereHSN_TSN(aus: zeilen)
        if let hsn = hsnTsn.hsn {
            daten.hsn = hsn
        }
        if let tsn = hsnTsn.tsn {
            daten.tsn = normalisiereTSNAufDreiZeichen(tsn)
        }
        
        if let karosserie = extrahiereKarosserieform(aus: zeilen) {
            daten.karosserieform = karosserie
        }
        
        if let farbe = extrahiereFarbeR(aus: zeilen) {
            daten.farbe = farbe
        }
        
        if let kraft = extrahiereKraftstoff(aus: volltext) {
            daten.kraftstoff = kraft
        }

        if let hubraum = extrahiereHubraumCCM(aus: volltext, zeilen: zeilen) {
            daten.hubraumCCM = hubraum
        }
        
        if let ps = extrahiereLeistungPS(aus: volltext, zeilen: zeilen) {
            daten.leistungPS = ps
        }
        
        return daten
    }

    private static func extrahiereVIN(aus text: String) -> String? {
        let muster = #"[A-HJ-NPR-Z0-9]{17}"#
        guard let regex = try? NSRegularExpression(pattern: muster),
              let treffer = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let bereich = Range(treffer.range, in: text) else { return nil }
        return String(text[bereich])
    }

    private static func extrahiereErstzulassung(aus zeilen: [String], volltext: String) -> String? {
        let schluesselworte = ["erstzulassung", "datum", "zu k", "zuk", "zulassung"]
        for i in zeilen.indices {
            let aktuelle = bereinigeFeldWert(zeilen[i]).lowercased()
            guard schluesselworte.contains(where: { aktuelle.contains($0) }) else { continue }

            let kontext = [zeilen[i], i + 1 < zeilen.count ? zeilen[i + 1] : ""].joined(separator: " ")
            if let datum = extrahiereDatumAusText(kontext) {
                return datum
            }
        }
        return extrahiereBaujahr(aus: volltext)
    }

    private static func extrahiereBaujahr(aus text: String) -> String? {
        let muster = #"\b(\d{2})[./](\d{2})[./]((?:19|20)\d{2})\b"#
        guard let regex = try? NSRegularExpression(pattern: muster) else { return nil }
        let aktuellesJahr = Calendar.current.component(.year, from: Date())
        var kandidaten: [(tag: Int, monat: Int, jahr: Int)] = []

        for treffer in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard treffer.numberOfRanges >= 4,
                  let tagBereich = Range(treffer.range(at: 1), in: text),
                  let monatBereich = Range(treffer.range(at: 2), in: text),
                  let jahrBereich = Range(treffer.range(at: 3), in: text),
                  let tag = Int(text[tagBereich]),
                  let monat = Int(text[monatBereich]),
                  let jahr = Int(text[jahrBereich]),
                  (1...31).contains(tag),
                  (1...12).contains(monat),
                  jahr >= 1970 && jahr <= aktuellesJahr else { continue }

            kandidaten.append((tag, monat, jahr))
        }

        // Bei mehreren Treffern die aelteste Erstzulassung bevorzugen.
        guard let bestes = kandidaten.min(by: {
            if $0.jahr != $1.jahr { return $0.jahr < $1.jahr }
            if $0.monat != $1.monat { return $0.monat < $1.monat }
            return $0.tag < $1.tag
        }) else { return nil }

        return String(format: "%02d.%02d.%04d", bestes.tag, bestes.monat, bestes.jahr)
    }

    private static func extrahiereDatumAusText(_ text: String) -> String? {
        let muster = #"\b(\d{2})[./](\d{2})[./]((?:19|20)\d{2})\b"#
        guard let regex = try? NSRegularExpression(pattern: muster),
              let treffer = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              treffer.numberOfRanges >= 4,
              let tagBereich = Range(treffer.range(at: 1), in: text),
              let monatBereich = Range(treffer.range(at: 2), in: text),
              let jahrBereich = Range(treffer.range(at: 3), in: text),
              let tag = Int(text[tagBereich]),
              let monat = Int(text[monatBereich]),
              let jahr = Int(text[jahrBereich]),
              (1...31).contains(tag),
              (1...12).contains(monat),
              (1970...Calendar.current.component(.year, from: Date())).contains(jahr)
        else { return nil }

        return String(format: "%02d.%02d.%04d", tag, monat, jahr)
    }

    private static func extrahiereFeldCode(_ codes: [String], in zeilen: [String]) -> String? {
        for (i, zeile) in zeilen.enumerated() {
            let bereinigt = kompaktZeile(zeile)
            for code in codes {
                let escaped = NSRegularExpression.escapedPattern(for: code)
                let muster = #"^\s*"# + escaped + #"\s*[:\-|]?\s*(.*)$"#
                guard let regex = try? NSRegularExpression(pattern: muster, options: .caseInsensitive),
                      let treffer = regex.firstMatch(in: bereinigt, range: NSRange(bereinigt.startIndex..., in: bereinigt)),
                      treffer.numberOfRanges >= 2 else { continue }

                if let restBereich = Range(treffer.range(at: 1), in: bereinigt) {
                    let rest = bereinigeFeldWert(String(bereinigt[restBereich]))
                    if istPlausiblerFeldWert(rest) { return rest }
                }

                if i + 1 < zeilen.count {
                    let naechste = bereinigeFeldWert(zeilen[i + 1])
                    if istPlausiblerFeldWert(naechste) { return naechste }
                }
            }
        }
        return nil
    }

    private static func extrahiereMarkeD1(aus zeilen: [String]) -> String? {
        guard let d1Index = findeFeldIndex(in: zeilen, muster: #"^\s*D\s*\.?\s*1\b"#) else { return nil }
        let ende = findeFeldIndex(in: zeilen, muster: #"^\s*D\s*\.?\s*2\b"#) ?? (d1Index + 5)
        let upper = min(zeilen.count, max(d1Index + 1, ende))
        guard d1Index < upper else { return nil }

        let fenster = zeilen[d1Index..<upper]
        for raw in fenster {
            let zeile = bereinigeFeldWert(raw)
            if let bekannteMarke = erkenneBekannteMarke(in: zeile) {
                return bekannteMarke
            }
            let ohneCode = zeile
                .replacingOccurrences(of: #"^\s*D\s*\.?\s*1\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\b(Marke|Hersteller)\b"#, with: "", options: [.regularExpression, .caseInsensitive])
            if let token = letzterSinnvollerToken(in: ohneCode), istPlausiblerFeldWert(token), token.lowercased() != "nummer" {
                return token.uppercased()
            }
        }
        return nil
    }

    private static func extrahiereHandelsbezeichnungD3(aus zeilen: [String]) -> String? {
        guard let d3Index = findeFeldIndex(in: zeilen, muster: #"^\s*D\s*\.?\s*3\b"#) else { return nil }
        let ende = (d3Index + 1 ..< zeilen.count).first { idx in
            let zeile = bereinigeFeldWert(zeilen[idx])
            if zeile.range(of: #"\bD\s*\.?\s*3\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                return false
            }
            return istBeginnNeuesFeld(zeile)
        } ?? (d3Index + 6)
        let upper = min(zeilen.count, max(d3Index + 1, ende))
        guard d3Index < upper else { return nil }

        let fenster = zeilen[d3Index..<upper]
        for raw in fenster {
            let zeile = bereinigeFeldWert(raw)
            let hatD3Label = zeile.range(of: #"\bD\s*\.?\s*3\b"#, options: [.regularExpression, .caseInsensitive]) != nil

            // D.2-Variante/Version niemals als D.3 übernehmen.
            if !hatD3Label,
               zeile.range(of: #"\bD\s*\.?\s*2\b|\bVariante\b|\bVersion\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                continue
            }

            var relevanterTeil = zeile
            if hatD3Label,
               let d3Range = relevanterTeil.range(of: #"\bD\s*\.?\s*3\b"#, options: [.regularExpression, .caseInsensitive]) {
                relevanterTeil = String(relevanterTeil[d3Range.upperBound...])
            }

            // Falls OCR in derselben Zeile D.2/Variante-Version mitliest, verwerfen.
            if relevanterTeil.range(of: #"\bD\s*\.?\s*2\b|\bVariante\b|\bVersion\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                continue
            }

            let ohneCode = relevanterTeil
                .replacingOccurrences(of: #"^\s*[:\-]?\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\bHandelsbezeichnung(?:\(en\))?\b"#, with: "", options: [.regularExpression, .caseInsensitive])
            let kandidat = bereinigeFeldWert(ohneCode)

            // Typischer D.2-Variante/Versionscode wie "LZBAA402" verhindern.
                let istVersionCode = kandidat.range(of: #"^(?=.*[A-Z])(?=.*\d)[A-Z0-9]{5,12}$"#, options: .regularExpression) != nil
                let istKompakterCodeMitZiffern = kandidat.range(of: #"^(?=.*[A-Z])(?=.*\d)[A-Z0-9\-]{4,10}$"#, options: .regularExpression) != nil && !kandidat.contains(" ")
                let hatMindestensEinenBuchstaben = kandidat.range(of: #"[A-ZÄÖÜa-zäöü]"#, options: .regularExpression) != nil

            // Strikte Filter: mind. 4 Zeichen, keine Sonderzeichen am Ende, keine offensichtlichen OCR-Fehler
            if kandidat.count >= 4,
                    kandidat.count <= 36,
                    hatMindestensEinenBuchstaben,
               !istVersionCode,
                    !istKompakterCodeMitZiffern,
               !kandidat.lowercased().contains("marke"),
               !kandidat.lowercased().contains("handelsbezeichnung"),
               !kandidat.lowercased().contains("handelsbeznichnung"),
               !kandidat.lowercased().contains("handels"),
               !kandidat.hasSuffix(")"),
               !kandidat.hasSuffix("("),
               !kandidat.hasSuffix("-"),
               !kandidat.contains("drungten"),
               !kandidat.contains("drung"),
               istPlausiblerFeldWert(kandidat) {
                return kandidat.uppercased()
            }
        }
        return nil
    }

    private static func extrahiereFarbeR(aus zeilen: [String]) -> String? {
        let bekannte_farben = ["weiß", "schwarz", "rot", "blau", "grün", "gelb", "orange", "grau", "silber", "gold", "braun", "beige", "violett", "rosa", "creme", "bordeaux", "turquoise", "anthrazit"]
        
        for (i, zeile) in zeilen.enumerated() {
            let bereinigt = kompaktZeile(zeile)
            if bereinigt.range(of: #"^\s*R\b"#, options: .regularExpression) == nil { continue }

            let ohneCode = bereinigt.replacingOccurrences(of: #"^\s*R\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            let ohneLabel = ohneCode.replacingOccurrences(of: #"\b(Farbe\s+des\s+Fahrzeugs|Farbe\s+des|Farbe)\b"#, with: "", options: [.regularExpression, .caseInsensitive])
            let wert = bereinigeFeldWert(ohneLabel)
            // Nur akzeptieren wenn: nicht-leer, 3+ Zeichen, echte Farbe oder plausibel, kein Label
            if !wert.isEmpty,
               wert.count >= 3,
               istPlausiblerFeldWert(wert),
               !enthaeltCodePraefix(wert),
               !wert.lowercased().contains("farbe") {
                // Check: ist es eine bekannte Farbe oder mindestens 4+ Zeichen plausibel?
                let isKnownColor = bekannte_farben.contains { wert.lowercased().contains($0) }
                if isKnownColor || wert.count >= 5 {
                    return wert
                }
            }

            if i + 1 < zeilen.count {
                let naechste = bereinigeFeldWert(zeilen[i + 1])
                if !naechste.isEmpty,
                   naechste.count >= 3,
                   istPlausiblerFeldWert(naechste),
                   !enthaeltCodePraefix(naechste),
                   !naechste.lowercased().contains("farbe") {
                    let isKnownColor = bekannte_farben.contains { naechste.lowercased().contains($0) }
                    if isKnownColor || naechste.count >= 5 {
                        return naechste
                    }
                }
            }
        }
        return nil
    }
    
    private static func extrahiereBriefNummer(aus zeilen: [String]) -> String? {
           // Briefnummer sitzt oben links – zuerst in den ersten 12 Zeilen suchen
           let topZeilen = Array(zeilen.prefix(12))
           // Muster von spezifisch nach allgemein, z. B. BY123456789, NW12345678, I12345678901
           let musterListe = [
               #"\b[A-Z]{2,3}\d{7,11}\b"#,
               #"\b[A-Z]\d{8,12}\b"#,
               #"\b[A-Z]{2,3}\d{6}\b"#,
           ]
           for muster in musterListe {
               guard let regex = try? NSRegularExpression(pattern: muster) else { continue }
               for zeile in topZeilen {
                   let z = bereinigeFeldWert(zeile)
                   if let t = regex.firstMatch(in: z, range: NSRange(z.startIndex..., in: z)),
                      let bereich = Range(t.range, in: z) {
                       let kandidat = String(z[bereich])
                       // VIN (genau 17 Zeichen) und Kürzestcodes ausschließen
                       if kandidat.count >= 8 && kandidat.count != 17 { return kandidat }
                   }
               }
           }
           // Fallback: gesamter Text mit bewährtem Muster
           let volltext = zeilen.joined(separator: " ")
           guard let regex = try? NSRegularExpression(pattern: #"\b[A-Z]{2}\d{6,8}\b"#),
                 let treffer = regex.firstMatch(in: volltext, range: NSRange(volltext.startIndex..., in: volltext)),
                 let bereich = Range(treffer.range, in: volltext) else { return nil }
           let k = String(volltext[bereich])
           return k.count != 17 ? k : nil
    }
    
    private static func extrahiereD1Typ(aus zeilen: [String]) -> String? {
           // Laut EU-Norm steht Typ in Feld D.2 – zuerst dort suchen (mind. 3 Ziffern!)
           if let d2Index = findeFeldIndex(in: zeilen, muster: #"^\s*D\s*\.?\s*2\b"#) {
               let endeD2 = findeFeldIndex(in: zeilen, muster: #"^\s*D\s*\.?\s*3\b"#) ?? (d2Index + 4)
               let upperD2 = min(zeilen.count, max(d2Index + 1, endeD2))
               for i in d2Index..<upperD2 {
                   let zeile = bereinigeFeldWert(zeilen[i])
                   let ohneCode = zeile
                       .replacingOccurrences(of: #"^\s*D\s*\.?\s*2\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
                       .replacingOccurrences(of: #"\b(Typ|Variante|Version)\b"#, with: "", options: [.regularExpression, .caseInsensitive])
                   if let wert = ersterRegexTreffer(in: ohneCode, muster: #"\b\d{3,5}[A-Z]{0,2}\b"#),
                      !["nummer", "version"].contains(wert.lowercased()) {
                       return wert
                   }
               }
           }
           // Fallback: in D.1-Bereich nach "Typ" / "D.1a" suchen (mind. 3 Ziffern!)
           guard let d1Index = findeFeldIndex(in: zeilen, muster: #"^\s*D\s*\.?\s*1\b"#) else { return nil }
           let endeD1 = findeFeldIndex(in: zeilen, muster: #"^\s*D\s*\.?\s*2\b"#) ?? (d1Index + 5)
           let upperD1 = min(zeilen.count, max(d1Index + 1, endeD1))
           for i in d1Index..<upperD1 {
               let zeile = bereinigeFeldWert(zeilen[i])
               guard zeile.range(of: #"\bTyp\b|\bD\s*\.?\s*1a\b"#, options: [.regularExpression, .caseInsensitive]) != nil else { continue }
               if let wert = ersterRegexTreffer(in: zeile, muster: #"\b\d{3,5}[A-Z]?\b"#), wert.lowercased() != "nummer" { return wert }
               if i + 1 < zeilen.count,
                  let wert = ersterRegexTreffer(in: zeilen[i + 1], muster: #"\b\d{3,5}[A-Z]?\b"#) { return wert }
           }
           return nil
    }
    
    private static func extrahiereHSN_TSN(aus zeilen: [String]) -> (hsn: String?, tsn: String?) {
        var hsn: String?
        var tsn: String?

        for (i, zeile) in zeilen.enumerated() {
            let bereinigt = bereinigeFeldWert(zeile)

            if hsn == nil, bereinigt.contains("2.1") {
                if let wert = ersterRegexTreffer(in: bereinigt, muster: #"\b\d{4}\b"#) {
                    hsn = wert
                } else if i + 1 < zeilen.count,
                          let wert = ersterRegexTreffer(in: zeilen[i + 1], muster: #"\b\d{4}\b"#) {
                    hsn = wert
                }
            }

            if tsn == nil, bereinigt.contains("2.2") {
                let suchfenster = ([bereinigt] + [i + 1, i + 2].compactMap { idx in
                    idx < zeilen.count ? bereinigeFeldWert(zeilen[idx]) : nil
                }).joined(separator: " ")

                // Strenger: TSN muss im Regelfall einen Buchstabenblock + Leerzeichen + Zahlenblock haben.
                if let regex = try? NSRegularExpression(pattern: #"\b([A-Z]{2,4}\s+\d{4,6}(?:\s+\d)?)\b"#),
                   let treffer = regex.firstMatch(in: suchfenster, range: NSRange(suchfenster.startIndex..., in: suchfenster)),
                   let bereich = Range(treffer.range(at: 1), in: suchfenster) {
                    tsn = normalisiereTSNAufDreiZeichen(String(suchfenster[bereich]))
                }
            }

            if hsn != nil && tsn != nil { break }
        }

        return (hsn, tsn)
    }

    private static func normalisiereTSNAufDreiZeichen(_ text: String) -> String {
        let bereinigt = text.uppercased().replacingOccurrences(of: #"[^A-Z0-9]"#, with: "", options: .regularExpression)
        return String(bereinigt.prefix(3))
    }
    
    private static func extrahiereKarosserieform(aus zeilen: [String]) -> String? {
        let volltext = zeilen.joined(separator: " ")
           let karosserieformen = ["Limousine", "Schräghecklimousine", "Stufenhecklimousine", "Kombi", "SUV", "Coupe", "Cabriolet", "Van", "Minibus", "Pick-up", "Geländewagen", "Cabrio", "Shooting Brake"]
        
        for form in karosserieformen {
            if volltext.range(of: form, options: .caseInsensitive) != nil {
                return form
            }
        }
           // Feld J (EU-Norm: Aufbauart des Fahrzeugs) mit EG-Schlüsselcodes
           if let jIndex = findeFeldIndex(in: zeilen, muster: #"^\s*J\b"#) {
               let egCodes: [String: String] = [
                   "AA": "Limousine", "AB": "Kombi", "AC": "Coupe",
                   "AD": "Cabriolet", "AE": "Van", "AF": "Van",
                   "AG": "Geländewagen", "AX": "Geländewagen",
                   "BC": "SUV", "BA": "Kleinwagen",
               ]
               for i in jIndex..<min(jIndex + 3, zeilen.count) {
                   let zeile = bereinigeFeldWert(zeilen[i])
                       .replacingOccurrences(of: #"^\s*J\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
                       .replacingOccurrences(of: #"\bAufbauart(?:\s+des\s+Fahrzeugs)?\b"#, with: "", options: [.regularExpression, .caseInsensitive])
                   let code = bereinigeFeldWert(zeile).uppercased()
                   if let form = egCodes[code] { return form }
                   // Rohen Code zurückgeben falls plausibel
                   if code.range(of: #"^[A-Z]{2,3}$"#, options: .regularExpression) != nil { return code }
               }
           }
           return nil
    }

    private static func extrahiereKraftstoff(aus text: String) -> String? {
        let t = text.lowercased()
        if t.contains("diesel") { return "Diesel" }
        if t.contains("benzin") || t.contains("ottokraftstoff") { return "Benzin" }
        if t.contains("elektr") { return "Elektro" }
        if t.contains("hybrid") { return "Hybrid/Benzin" }
        if t.contains("erdgas") || t.contains("cng") { return "Erdgas (CNG)" }
        if t.contains("lpg") || t.contains("autogas") { return "LPG (Autogas)" }
        if t.contains("wasserstoff") || t.contains("hydrogen") { return "Wasserstoff" }
        return nil
    }

    private static func extrahiereLeistungPS(aus text: String, zeilen: [String]) -> String? {
        if let kw = extrahiereP2KW(aus: zeilen) {
            return String(Int((kw * 1.35962).rounded()))
        }

        let musterMitKW = #"(\d{1,3}(?:[\.,]\d{1,2})?)\s*[kK]\s*[wW]\b"#
        if let regex = try? NSRegularExpression(pattern: musterMitKW) {
            for treffer in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard treffer.numberOfRanges >= 2,
                      let kwBereich = Range(treffer.range(at: 1), in: text) else { continue }
                let kwText = String(text[kwBereich]).replacingOccurrences(of: ",", with: ".")
                if let kw = Double(kwText), (15...800).contains(kw) {
                    return String(Int((kw * 1.35962).rounded()))
                }
            }
        }

        return nil
    }

    private static func extrahiereHubraumCCM(aus text: String, zeilen: [String]) -> String? {
        for (i, raw) in zeilen.enumerated() {
            let zeile = bereinigeFeldWert(raw)
            guard zeile.range(of: #"\bP\s*\.?\s*1\b"#, options: [.regularExpression, .caseInsensitive]) != nil else { continue }

            let kandidaten = [
                zeile,
                i + 1 < zeilen.count ? bereinigeFeldWert(zeilen[i + 1]) : "",
            ].joined(separator: " ")

            if let regex = try? NSRegularExpression(pattern: #"\b(\d{2,5})\b"#) {
                for treffer in regex.matches(in: kandidaten, range: NSRange(kandidaten.startIndex..., in: kandidaten)) {
                    guard let r = Range(treffer.range(at: 1), in: kandidaten),
                          let wert = Int(kandidaten[r]),
                          (400...12000).contains(wert) else { continue }
                    return String(wert)
                }
            }
        }

        if let regex = try? NSRegularExpression(pattern: #"\b(?:Hubraum|ccm|cm3|cm\^3)\b[^\d]{0,12}(\d{2,5})\b"#, options: .caseInsensitive),
           let treffer = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r = Range(treffer.range(at: 1), in: text),
           let wert = Int(text[r]),
           (400...12000).contains(wert) {
            return String(wert)
        }

        return nil
    }

    private static func extrahiereP2KW(aus zeilen: [String]) -> Double? {
        guard let p2Index = findeFeldIndex(in: zeilen, muster: #"^\s*P\s*\.?\s*2\b"#) else { return nil }

        let ende = (p2Index + 1 ..< zeilen.count).first { idx in
            istBeginnNeuesFeld(zeilen[idx])
        } ?? min(zeilen.count, p2Index + 4)

        let upper = min(zeilen.count, max(p2Index + 1, ende))
        for i in p2Index..<upper {
            var zeile = bereinigeFeldWert(zeilen[i])

            zeile = zeile
                .replacingOccurrences(of: #"^\s*P\s*\.?\s*2\s*[:\-]?\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\bNennleistung\b|\bLeistung\b|\bkw\b"#, with: " ", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)

            if let regex = try? NSRegularExpression(pattern: #"\b(\d{1,3}(?:[\.,]\d{1,2})?)\b"#) {
                for treffer in regex.matches(in: zeile, range: NSRange(zeile.startIndex..., in: zeile)) {
                    guard let wertBereich = Range(treffer.range(at: 1), in: zeile) else { continue }
                    let kwText = String(zeile[wertBereich]).replacingOccurrences(of: ",", with: ".")
                    if let kw = Double(kwText), (15...800).contains(kw) {
                        return kw
                    }
                }
            }
        }

        // Fallback: OCR kann "P2", "P.2" oder "P 2" uneinheitlich erkennen.
        for raw in zeilen {
            let zeile = bereinigeFeldWert(raw)
            guard zeile.range(of: #"\bP\s*\.?\s*2\b"#, options: [.regularExpression, .caseInsensitive]) != nil else { continue }

            let nachP2 = zeile.replacingOccurrences(of: #"^.*?\bP\s*\.?\s*2\b\s*[:\-]?\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            if let regex = try? NSRegularExpression(pattern: #"\b(\d{1,3}(?:[\.,]\d{1,2})?)\b"#) {
                for treffer in regex.matches(in: nachP2, range: NSRange(nachP2.startIndex..., in: nachP2)) {
                    guard let wertBereich = Range(treffer.range(at: 1), in: nachP2) else { continue }
                    let kwText = String(nachP2[wertBereich]).replacingOccurrences(of: ",", with: ".")
                    if let kw = Double(kwText), (15...800).contains(kw) {
                        return kw
                    }
                }
            }
        }

        return nil
    }

    private static func kompaktZeile(_ text: String) -> String {
        (text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).first ?? text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func bereinigeFeldWert(_ text: String) -> String {
        let einzeilig = kompaktZeile(text)
        let ohnePipes = einzeilig.replacingOccurrences(of: "|", with: " ")
        let ohneMehrfachLeerzeichen = ohnePipes.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return ohneMehrfachLeerzeichen.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func istPlausiblerFeldWert(_ text: String) -> Bool {
        let t = bereinigeFeldWert(text)
        if t.isEmpty || t.count < 2 { return false }
        if enthaeltKyrillisch(t) { return false }
        let invalid = ["marke", "morke", "morxe", "typ", "nummer", "handelsbezeichnung", "farbe", "fahrzeugs", "code", "prufziffer", "pruefziffer"]
        return !invalid.contains(t.lowercased())
    }

    private static func enthaeltCodePraefix(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.hasPrefix("d.1") || t.hasPrefix("d1") || t.hasPrefix("d.2") || t.hasPrefix("d2") || t.hasPrefix("d.3") || t.hasPrefix("d3") || t.hasPrefix("(2.1)") || t.hasPrefix("(2.2)") || t.hasPrefix("r ")
    }

    private static func ersterRegexTreffer(in text: String, muster: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: muster, options: .caseInsensitive),
              let treffer = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let bereich = Range(treffer.range, in: text) else { return nil }
        return String(text[bereich])
    }

    private static func istBeginnNeuesFeld(_ text: String) -> Bool {
        let t = bereinigeFeldWert(text)
        if t.isEmpty { return false }
        return t.range(of: #"^(D\s*\.?\s*\d|\(\d+\.?\d*\)|R\b|P\.?\d\b|K\b|F\b|E\b)"#, options: .regularExpression) != nil
    }

    private static func letzterSinnvollerToken(in text: String) -> String? {
        let cleaned = bereinigeFeldWert(text)
        guard !cleaned.isEmpty else { return nil }
        let teile = cleaned.split(separator: " ").map(String.init)
        for token in teile.reversed() {
            let t = token.trimmingCharacters(in: CharacterSet(charactersIn: "-:;,.()[]{}"))
            guard t.count >= 2 else { continue }
            if t.range(of: #"^[A-Za-z0-9]{2,10}$"#, options: .regularExpression) != nil {
                return t
            }
        }
        return nil
    }

    private static func extrahiereMarkeFallback(aus text: String) -> String? {
        erkenneBekannteMarke(in: text)
    }

    private static func erkenneBekannteMarke(in text: String) -> String? {
        let t = bereinigeFeldWert(text)
        guard !t.isEmpty else { return nil }

        for marke in FahrzeugOptionen.marken {
            if t.range(of: #"\b"# + NSRegularExpression.escapedPattern(for: marke) + #"\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                return marke
            }
        }
        return nil
    }

    static func liveTextInZone(from bild: UIImage, zone: CGRect) -> String {
        guard let cgImage = bild.cgImage else { return "" }
        let zeilen = erkennenTextInZone(cgImage: cgImage, zone: zone, usesLanguageCorrection: false)
        let zeilenMitKorrektur = erkennenTextInZone(cgImage: cgImage, zone: zone, usesLanguageCorrection: true)

        let kombiniert = (zeilen + zeilenMitKorrektur)
            .map { bereinigeFeldWert($0) }
            .filter { !$0.isEmpty }

        return kombiniert.joined(separator: " ")
    }

    private static func findeFeldIndex(in zeilen: [String], muster: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: muster, options: [.caseInsensitive]) else { return nil }
        for (idx, zeile) in zeilen.enumerated() {
            let text = bereinigeFeldWert(zeile)
            if regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                return idx
            }
        }
        return nil
    }
}

struct KFZBriefKameraView: UIViewControllerRepresentable {
    @Binding var bild: UIImage?

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.allowsEditing = false
        picker.showsCameraControls = false
        if UIImagePickerController.isFlashAvailable(for: .rear) {
            picker.cameraFlashMode = .off
        }

        let overlay = KFZBriefAusrichtungsOverlayView(frame: picker.view.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.onCapture = { [weak picker] in
            picker?.takePicture()
        }
        overlay.onFlashToggle = { [weak picker] istAn in
            guard let picker,
                  UIImagePickerController.isFlashAvailable(for: .rear) else { return }
            picker.cameraFlashMode = istAn ? .on : .off
        }
        overlay.onCancel = { [weak picker, weak coordinator = context.coordinator] in
            guard let picker else { return }
            coordinator?.imagePickerControllerDidCancel(picker)
        }
        picker.cameraOverlayView = overlay
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: UIImagePickerController, context _: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: KFZBriefKameraView

        init(_ parent: KFZBriefKameraView) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            parent.bild = info[.originalImage] as? UIImage
            picker.dismiss(animated: true)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true)
        }
    }
}

final class KFZBriefAusrichtungsOverlayView: UIView {
    private let dimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let hintLabel = UILabel()
    private let captureButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)
    private let flashButton = UIButton(type: .system)
    private var scanRect: CGRect = .zero
    private var lastBounds: CGRect = .zero
    private var flashAn = false

    struct FeldGuide {
        let titel: String
        let x: CGFloat
        let y: CGFloat
        let w: CGFloat
        let h: CGFloat
    }

    var onCapture: (() -> Void)?
    var onCancel: (() -> Void)?
    var onFlashToggle: ((Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = true
        backgroundColor = .clear

        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = UIColor.black.withAlphaComponent(0.28).cgColor
        layer.addSublayer(dimLayer)

        borderLayer.strokeColor = UIColor.white.withAlphaComponent(0.95).cgColor
        borderLayer.fillColor = UIColor.clear.cgColor
        borderLayer.lineWidth = 2
        layer.addSublayer(borderLayer)

        hintLabel.text = "KFZ-Brief innerhalb des Rahmens ausrichten"
        hintLabel.textColor = .white
        hintLabel.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        hintLabel.textAlignment = .center
        hintLabel.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        hintLabel.layer.cornerRadius = 10
        hintLabel.clipsToBounds = true
        addSubview(hintLabel)

        captureButton.setTitle("Foto", for: .normal)
        captureButton.setTitleColor(.white, for: .normal)
        captureButton.titleLabel?.font = UIFont.systemFont(ofSize: 18, weight: .bold)
        captureButton.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.9)
        captureButton.layer.cornerRadius = 26
        captureButton.addTarget(self, action: #selector(captureTapped), for: .touchUpInside)
        addSubview(captureButton)

        cancelButton.setTitle("Abbrechen", for: .normal)
        cancelButton.setTitleColor(.white, for: .normal)
        cancelButton.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        cancelButton.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        cancelButton.layer.cornerRadius = 20
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        addSubview(cancelButton)

        flashButton.setTitleColor(.white, for: .normal)
        flashButton.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
        flashButton.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        flashButton.layer.cornerRadius = 20
        flashButton.addTarget(self, action: #selector(flashTapped), for: .touchUpInside)
        addSubview(flashButton)
        aktualisiereFlashButton()

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        if scanRect == .zero || lastBounds != bounds {
            scanRect = defaultScanRect(in: bounds)
            lastBounds = bounds
        }

        clampScanRectToBounds()

        let outer = UIBezierPath(rect: bounds)
        let inner = UIBezierPath(roundedRect: scanRect, cornerRadius: 14)
        outer.append(inner)
        dimLayer.path = outer.cgPath

        borderLayer.path = inner.cgPath

        hintLabel.frame = CGRect(x: 22, y: max(scanRect.minY - 54, 16), width: bounds.width - 44, height: 34)
        captureButton.frame = CGRect(x: (bounds.width - 180) / 2, y: bounds.height - 172, width: 180, height: 52)
        cancelButton.frame = CGRect(x: 20, y: 52, width: 128, height: 40)
        flashButton.frame = CGRect(x: bounds.width - 148, y: 52, width: 128, height: 40)

        // Eckmarkierungen und Zielfelder zeichnen
        layer.sublayers?.removeAll(where: { $0.name == "cornerGuide" || $0.name == "fieldGuide" || $0.name == "fieldGuideLabel" })
        let cornerLen: CGFloat = 28
        let cornerWidth: CGFloat = 4
        let corners: [(CGPoint, CGPoint, CGPoint)] = [
            (CGPoint(x: scanRect.minX, y: scanRect.minY), CGPoint(x: scanRect.minX + cornerLen, y: scanRect.minY), CGPoint(x: scanRect.minX, y: scanRect.minY + cornerLen)),
            (CGPoint(x: scanRect.maxX, y: scanRect.minY), CGPoint(x: scanRect.maxX - cornerLen, y: scanRect.minY), CGPoint(x: scanRect.maxX, y: scanRect.minY + cornerLen)),
            (CGPoint(x: scanRect.minX, y: scanRect.maxY), CGPoint(x: scanRect.minX + cornerLen, y: scanRect.maxY), CGPoint(x: scanRect.minX, y: scanRect.maxY - cornerLen)),
            (CGPoint(x: scanRect.maxX, y: scanRect.maxY), CGPoint(x: scanRect.maxX - cornerLen, y: scanRect.maxY), CGPoint(x: scanRect.maxX, y: scanRect.maxY - cornerLen))
        ]

        for corner in corners {
            let path = UIBezierPath()
            path.move(to: corner.1)
            path.addLine(to: corner.0)
            path.addLine(to: corner.2)

            let cornerLayer = CAShapeLayer()
            cornerLayer.name = "cornerGuide"
            cornerLayer.path = path.cgPath
            cornerLayer.strokeColor = UIColor.systemBlue.cgColor
            cornerLayer.lineWidth = cornerWidth
            cornerLayer.fillColor = UIColor.clear.cgColor
            cornerLayer.lineCap = .round
            layer.addSublayer(cornerLayer)
        }

        for guide in feldGuides() {
            let rect = guide.rect(in: scanRect)

            let guideLayer = CAShapeLayer()
            guideLayer.name = "fieldGuide"
            guideLayer.path = UIBezierPath(roundedRect: rect, cornerRadius: 6).cgPath
            guideLayer.strokeColor = UIColor.systemRed.withAlphaComponent(0.95).cgColor
            guideLayer.fillColor = UIColor.systemRed.withAlphaComponent(0.08).cgColor
            guideLayer.lineWidth = 1.5
            layer.addSublayer(guideLayer)

            let labelLayer = CATextLayer()
            labelLayer.name = "fieldGuideLabel"
            labelLayer.string = guide.titel
            labelLayer.fontSize = 10
            labelLayer.font = UIFont.systemFont(ofSize: 10, weight: .bold)
            labelLayer.foregroundColor = UIColor.systemRed.cgColor
            labelLayer.backgroundColor = UIColor.black.withAlphaComponent(0.55).cgColor
            labelLayer.alignmentMode = .center
            labelLayer.contentsScale = UITraitCollection.current.displayScale
            labelLayer.cornerRadius = 4
            labelLayer.frame = CGRect(x: rect.minX + 4, y: rect.minY + 4, width: min(rect.width - 8, 52), height: 14)
            layer.addSublayer(labelLayer)
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let hitArea = scanRect.insetBy(dx: -34, dy: -34)
        if captureButton.frame.contains(point) || cancelButton.frame.contains(point) || flashButton.frame.contains(point) { return true }
        return hitArea.contains(point)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        scanRect.origin.x += translation.x
        scanRect.origin.y += translation.y
        gesture.setTranslation(.zero, in: self)

        clampScanRectToBounds()
        setNeedsLayout()
    }

    private func defaultScanRect(in bounds: CGRect) -> CGRect {
        // Scan-Rahmen auf Briefnummer-Feld oben ausgerichtet.
        let horizontalInset = bounds.width * 0.02
        let frameWidth = bounds.width - (horizontalInset * 2)
        let frameHeight = frameWidth * 0.72
        let top = max(bounds.height * 0.02, 18)
        return CGRect(x: horizontalInset, y: top, width: frameWidth, height: min(frameHeight, bounds.height * 0.80))
    }

    private func clampScanRectToBounds() {
        let minX: CGFloat = 12
        let maxX: CGFloat = max(minX, bounds.width - scanRect.width - 12)
        let minY: CGFloat = 70
        let maxY: CGFloat = max(minY, bounds.height - scanRect.height - 120)

        scanRect.origin.x = min(max(scanRect.origin.x, minX), maxX)
        scanRect.origin.y = min(max(scanRect.origin.y, minY), maxY)
    }

    @objc private func captureTapped() {
        onCapture?()
    }

    @objc private func cancelTapped() {
        onCancel?()
    }

    @objc private func flashTapped() {
        flashAn.toggle()
        aktualisiereFlashButton()
        onFlashToggle?(flashAn)
    }

    private func aktualisiereFlashButton() {
        flashButton.setTitle(flashAn ? "Blitz an" : "Blitz aus", for: .normal)
        flashButton.backgroundColor = flashAn ? UIColor.systemYellow.withAlphaComponent(0.8) : UIColor.black.withAlphaComponent(0.45)
    }

    private func feldGuides() -> [FeldGuide] {
        KFZBriefKalibrierung.resolvedFelder().map {
            FeldGuide(titel: $0.titel, x: $0.x, y: $0.y, w: $0.w, h: $0.h)
        }
    }

    func currentScanRect() -> CGRect {
        scanRect
    }
}

private extension KFZBriefAusrichtungsOverlayView.FeldGuide {
    func rect(in container: CGRect) -> CGRect {
        CGRect(
            x: container.minX + container.width * x,
            y: container.minY + container.height * y,
            width: container.width * w,
            height: container.height * h
        )
    }
}

struct KFZBriefKameraWrapperView: View {
    @Binding var bild: UIImage?

    var body: some View {
        KFZBriefKameraView(bild: $bild)
            .ignoresSafeArea()
    }
}

struct KFZBriefAusschnittView: View {
    private struct RahmenQuad {
        let topLeft: CGPoint
        let topRight: CGPoint
        let bottomLeft: CGPoint
        let bottomRight: CGPoint
    }

    private enum KalibrierModus: String, CaseIterable, Identifiable {
        case referenz = "Referenz"
        case felder = "Felder"

        var id: String { rawValue }
    }

    let bild: UIImage
    let onUebernehmen: (UIImage) -> Void
    let onAbbrechen: () -> Void

    @State private var ausschnitt: CGRect = .zero
    @State private var moveStart: CGRect = .zero
    @State private var resizeStart: CGRect = .zero
    @State private var handleMoveStart: CGRect = .zero
    @State private var kalibrierFeldID: String = "marke"
    @State private var offsetX: Double = 0
    @State private var offsetY: Double = 0
    @State private var offsetW: Double = 0
    @State private var offsetH: Double = 0
    @State private var zeigeKalibrierMenue: Bool = false
    @State private var kalibrierHinweis: String = ""
    @State private var liveOCRText: String = ""
    @State private var liveOCRAktiv: Bool = false
    @State private var liveOCRTask: Task<Void, Never>?
    @State private var kalibrierModus: KalibrierModus = .referenz
    @State private var referenzX: Double = 0.165
    @State private var referenzY: Double = 0.112
    @State private var referenzWinkel: Double = 0
    @State private var referenzStart: CGPoint?
    @State private var referenzX2: Double = 0.95
    @State private var referenzY2: Double = 0.90
    @State private var referenzStart2: CGPoint?
    @State private var referenzX3: Double = 0.95
    @State private var referenzY3: Double = 0.112
    @State private var referenzStart3: CGPoint?
    @State private var referenzX4: Double = 0.165
    @State private var referenzY4: Double = 0.90
    @State private var referenzStart4: CGPoint?
    @State private var ausgerichtetesVorschaubild: UIImage?
    @State private var interagiertMitAusschnitt: Bool = false

    struct FeldGuide: Identifiable {
        let id: String
        let titel: String
        let x: CGFloat
        let y: CGFloat
        let w: CGFloat
        let h: CGFloat
    }

    var body: some View {
        GeometryReader { geo in
            let imageFrame = aspectFitRect(for: bild.size, in: geo.size)
            let aktuellerAusschnitt = ausschnitt == .zero ? defaultCropRect(in: imageFrame) : ausschnitt
            let alleGuides = feldGuides()
            let sichtbareGuides = kalibrierModus == .felder
                ? alleGuides.filter { $0.id == kalibrierFeldID }
                : []
            let referenzpunkt = referenzpunkt(in: aktuellerAusschnitt)
            let referenzpunkt2 = referenzpunkt2(in: aktuellerAusschnitt)
            let referenzpunkt3 = CGPoint(
                x: aktuellerAusschnitt.minX + aktuellerAusschnitt.width * CGFloat(referenzX3),
                y: aktuellerAusschnitt.minY + aktuellerAusschnitt.height * CGFloat(referenzY3)
            )
            let referenzpunkt4 = CGPoint(
                x: aktuellerAusschnitt.minX + aktuellerAusschnitt.width * CGFloat(referenzX4),
                y: aktuellerAusschnitt.minY + aktuellerAusschnitt.height * CGFloat(referenzY4)
            )
            let zeigtEntzerrteReferenzVorschau = zeigeKalibrierMenue && kalibrierModus == .referenz && ausgerichtetesVorschaubild != nil

            ZStack {
                Color.black.ignoresSafeArea()

                Image(uiImage: bild)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)

                if zeigeKalibrierMenue,
                   kalibrierModus == .referenz,
                   !interagiertMitAusschnitt,
                   let preview = ausgerichtetesVorschaubild {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFill()
                        .frame(width: aktuellerAusschnitt.width, height: aktuellerAusschnitt.height)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .position(x: aktuellerAusschnitt.midX, y: aktuellerAusschnitt.midY)
                }

                Path { path in
                    path.addRect(CGRect(origin: .zero, size: geo.size))
                    path.addRoundedRect(in: aktuellerAusschnitt, cornerSize: CGSize(width: 12, height: 12))
                }
                .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))

                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white, lineWidth: 2)
                    .frame(width: aktuellerAusschnitt.width, height: aktuellerAusschnitt.height)
                    .position(x: aktuellerAusschnitt.midX, y: aktuellerAusschnitt.midY)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                interagiertMitAusschnitt = true
                                if moveStart == .zero { moveStart = aktuellerAusschnitt }
                                var next = moveStart
                                next.origin.x += value.translation.width
                                next.origin.y += value.translation.height
                                ausschnitt = clampedRect(next, in: imageFrame)
                            }
                            .onEnded { _ in
                                moveStart = .zero
                                interagiertMitAusschnitt = false
                                aktualisiereNachAusschnittAenderung(aktuellerAusschnitt: ausschnitt, imageFrame: imageFrame)
                            }
                    )

                Circle()
                    .fill(Color.blue)
                    .frame(width: 30, height: 30)
                    .overlay(Circle().stroke(Color.white, lineWidth: 2))
                    .position(x: aktuellerAusschnitt.minX, y: aktuellerAusschnitt.minY)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                interagiertMitAusschnitt = true
                                if handleMoveStart == .zero { handleMoveStart = aktuellerAusschnitt }
                                var next = handleMoveStart
                                next.origin.x += value.translation.width
                                next.origin.y += value.translation.height
                                ausschnitt = clampedRect(next, in: imageFrame)
                            }
                            .onEnded { _ in
                                handleMoveStart = .zero
                                interagiertMitAusschnitt = false
                                aktualisiereNachAusschnittAenderung(aktuellerAusschnitt: ausschnitt, imageFrame: imageFrame)
                            }
                    )

                if zeigeKalibrierMenue, kalibrierModus == .referenz, !zeigtEntzerrteReferenzVorschau, let ref = referenzpunkt {
                    let referenzHandleAbstand: CGFloat = 76

                    Path { path in
                        path.move(to: CGPoint(x: aktuellerAusschnitt.minX, y: ref.y))
                        path.addLine(to: CGPoint(x: aktuellerAusschnitt.maxX, y: ref.y))
                        path.move(to: CGPoint(x: ref.x, y: aktuellerAusschnitt.minY))
                        path.addLine(to: CGPoint(x: ref.x, y: aktuellerAusschnitt.maxY))
                    }
                    .stroke(Color.red.opacity(0.85), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))

                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)
                        .position(x: ref.x, y: ref.y)

                    Path { path in
                        path.move(to: CGPoint(x: ref.x - 10, y: ref.y))
                        path.addLine(to: CGPoint(x: ref.x + 10, y: ref.y))
                        path.move(to: CGPoint(x: ref.x, y: ref.y - 10))
                        path.addLine(to: CGPoint(x: ref.x, y: ref.y + 10))
                    }
                    .stroke(Color.red, lineWidth: 1.4)

                    Circle()
                        .fill(Color.red)
                        .frame(width: 28, height: 28)
                        .overlay(Circle().stroke(Color.white, lineWidth: 2))
                        .overlay(Image(systemName: "scope").font(.system(size: 12, weight: .bold)).foregroundColor(.white))
                        .position(x: ref.x + referenzHandleAbstand, y: ref.y - referenzHandleAbstand)
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    if referenzStart == nil {
                                        referenzStart = CGPoint(x: referenzX, y: referenzY)
                                    }
                                    let start = referenzStart ?? CGPoint(x: referenzX, y: referenzY)
                                    let nextX = start.x + (value.translation.width / max(aktuellerAusschnitt.width, 1))
                                    let nextY = start.y + (value.translation.height / max(aktuellerAusschnitt.height, 1))
                                    referenzX = Double(clampCGFloat(nextX, 0, 1))
                                    referenzY = Double(clampCGFloat(nextY, 0, 1))
                                    ausgerichtetesVorschaubild = nil
                                }
                                .onEnded { _ in
                                    referenzStart = nil
                                }
                        )

                    Text("Roten Punkt ziehen: D.1 oben/links")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.red)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .position(x: min(aktuellerAusschnitt.maxX - 110, ref.x + 120), y: max(aktuellerAusschnitt.minY + 16, ref.y - 28))

                    if let ref2 = referenzpunkt2 {
                        Path { path in
                            path.move(to: CGPoint(x: aktuellerAusschnitt.minX, y: ref2.y))
                            path.addLine(to: CGPoint(x: aktuellerAusschnitt.maxX, y: ref2.y))
                        }
                        .stroke(Color.blue.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))

                        Circle()
                            .fill(Color.blue)
                            .frame(width: 8, height: 8)
                            .position(x: ref2.x, y: ref2.y)

                        Path { path in
                            path.move(to: CGPoint(x: ref2.x - 10, y: ref2.y))
                            path.addLine(to: CGPoint(x: ref2.x + 10, y: ref2.y))
                            path.move(to: CGPoint(x: ref2.x, y: ref2.y - 10))
                            path.addLine(to: CGPoint(x: ref2.x, y: ref2.y + 10))
                        }
                        .stroke(Color.blue, lineWidth: 1.4)

                        Circle()
                            .fill(Color.blue)
                            .frame(width: 28, height: 28)
                            .overlay(Circle().stroke(Color.white, lineWidth: 2))
                            .overlay(Image(systemName: "scope").font(.system(size: 12, weight: .bold)).foregroundColor(.white))
                            .position(x: ref2.x - referenzHandleAbstand, y: ref2.y + referenzHandleAbstand)
                            .gesture(
                                DragGesture()
                                    .onChanged { value in
                                        if referenzStart2 == nil {
                                            referenzStart2 = CGPoint(x: referenzX2, y: referenzY2)
                                        }
                                        let start = referenzStart2 ?? CGPoint(x: referenzX2, y: referenzY2)
                                        let nextX = start.x + (value.translation.width / max(aktuellerAusschnitt.width, 1))
                                        let nextY = start.y + (value.translation.height / max(aktuellerAusschnitt.height, 1))
                                        referenzX2 = Double(clampCGFloat(nextX, 0, 1))
                                        referenzY2 = Double(clampCGFloat(nextY, 0, 1))
                                        ausgerichtetesVorschaubild = nil
                                    }
                                    .onEnded { _ in
                                        referenzStart2 = nil
                                    }
                            )

                        if referenzX2 > referenzX + 0.05, referenzY2 > referenzY + 0.08 {
                            Path { path in
                                path.move(to: CGPoint(x: ref.x, y: ref.y))
                                path.addLine(to: CGPoint(x: ref2.x, y: ref2.y))
                            }
                            .stroke(Color.orange, style: StrokeStyle(lineWidth: 1.5, dash: [6, 3]))
                        }

                        Text("Blauer Punkt: unten/rechts")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.blue)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .position(x: max(aktuellerAusschnitt.minX + 90, ref2.x - 100), y: min(aktuellerAusschnitt.maxY - 16, ref2.y + 28))

                        // Oben-rechts Kreuz (zusätzliche Referenz)
                        Circle()
                            .fill(Color.green)
                            .frame(width: 8, height: 8)
                            .position(x: referenzpunkt3.x, y: referenzpunkt3.y)
                        Path { path in
                            path.move(to: CGPoint(x: referenzpunkt3.x - 9, y: referenzpunkt3.y))
                            path.addLine(to: CGPoint(x: referenzpunkt3.x + 9, y: referenzpunkt3.y))
                            path.move(to: CGPoint(x: referenzpunkt3.x, y: referenzpunkt3.y - 9))
                            path.addLine(to: CGPoint(x: referenzpunkt3.x, y: referenzpunkt3.y + 9))
                        }
                        .stroke(Color.green, lineWidth: 1.4)
                        Circle()
                            .fill(Color.green)
                            .frame(width: 28, height: 28)
                            .overlay(Circle().stroke(Color.white, lineWidth: 2))
                            .position(x: referenzpunkt3.x - 76, y: referenzpunkt3.y + 76)
                            .gesture(
                                DragGesture()
                                    .onChanged { value in
                                        if referenzStart3 == nil {
                                            referenzStart3 = CGPoint(x: referenzX3, y: referenzY3)
                                        }
                                        let start = referenzStart3 ?? CGPoint(x: referenzX3, y: referenzY3)
                                        let nextX = start.x + (value.translation.width / max(aktuellerAusschnitt.width, 1))
                                        let nextY = start.y + (value.translation.height / max(aktuellerAusschnitt.height, 1))
                                        referenzX3 = Double(clampCGFloat(nextX, 0, 1))
                                        referenzY3 = Double(clampCGFloat(nextY, 0, 1))
                                        ausgerichtetesVorschaubild = nil
                                    }
                                    .onEnded { _ in
                                        referenzStart3 = nil
                                    }
                            )

                        // Unten-links Kreuz (zusätzliche Referenz)
                        Circle()
                            .fill(Color.yellow)
                            .frame(width: 8, height: 8)
                            .position(x: referenzpunkt4.x, y: referenzpunkt4.y)
                        Path { path in
                            path.move(to: CGPoint(x: referenzpunkt4.x - 9, y: referenzpunkt4.y))
                            path.addLine(to: CGPoint(x: referenzpunkt4.x + 9, y: referenzpunkt4.y))
                            path.move(to: CGPoint(x: referenzpunkt4.x, y: referenzpunkt4.y - 9))
                            path.addLine(to: CGPoint(x: referenzpunkt4.x, y: referenzpunkt4.y + 9))
                        }
                        .stroke(Color.yellow, lineWidth: 1.4)
                        Circle()
                            .fill(Color.yellow)
                            .frame(width: 28, height: 28)
                            .overlay(Circle().stroke(Color.white, lineWidth: 2))
                            .position(x: referenzpunkt4.x + 76, y: referenzpunkt4.y - 76)
                            .gesture(
                                DragGesture()
                                    .onChanged { value in
                                        if referenzStart4 == nil {
                                            referenzStart4 = CGPoint(x: referenzX4, y: referenzY4)
                                        }
                                        let start = referenzStart4 ?? CGPoint(x: referenzX4, y: referenzY4)
                                        let nextX = start.x + (value.translation.width / max(aktuellerAusschnitt.width, 1))
                                        let nextY = start.y + (value.translation.height / max(aktuellerAusschnitt.height, 1))
                                        referenzX4 = Double(clampCGFloat(nextX, 0, 1))
                                        referenzY4 = Double(clampCGFloat(nextY, 0, 1))
                                        ausgerichtetesVorschaubild = nil
                                    }
                                    .onEnded { _ in
                                        referenzStart4 = nil
                                    }
                            )
                    }
                }

                ForEach(sichtbareGuides) { guide in
                    let rect = guide.rect(in: aktuellerAusschnitt)
                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(guide.id == kalibrierFeldID ? Color.yellow : Color.red.opacity(0.95), lineWidth: 1.5)
                            .background(RoundedRectangle(cornerRadius: 6).fill((guide.id == kalibrierFeldID ? Color.yellow : Color.red).opacity(0.12)))

                        Text(guide.titel)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(guide.id == kalibrierFeldID ? .yellow : .red)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .offset(x: 4, y: 4)
                    }
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
                }

                // Stabiler Resize-Handle unten rechts
                Circle()
                    .fill(Color.yellow)
                    .frame(width: 28, height: 28)
                    .overlay(Circle().stroke(Color.black.opacity(0.25), lineWidth: 1))
                    .position(x: aktuellerAusschnitt.maxX, y: aktuellerAusschnitt.maxY)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                interagiertMitAusschnitt = true
                                if resizeStart == .zero { resizeStart = aktuellerAusschnitt }
                                let minW = imageFrame.width * 0.35
                                let minH = imageFrame.height * 0.25
                                let maxW = imageFrame.maxX - resizeStart.minX
                                let maxH = imageFrame.maxY - resizeStart.minY

                                let neueBreite = min(max(minW, resizeStart.width + value.translation.width), maxW)
                                let neueHoehe = min(max(minH, resizeStart.height + value.translation.height), maxH)

                                ausschnitt = CGRect(
                                    x: resizeStart.minX,
                                    y: resizeStart.minY,
                                    width: neueBreite,
                                    height: neueHoehe
                                )
                            }
                            .onEnded { _ in
                                resizeStart = .zero
                                interagiertMitAusschnitt = false
                                aktualisiereNachAusschnittAenderung(aktuellerAusschnitt: ausschnitt, imageFrame: imageFrame)
                            }
                    )

                VStack {
                    Text("Blauer Punkt verschiebt den Rahmen, gelber Punkt ändert die Größe")
                        .font(.caption)
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.45))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .padding(.top, 12)

                    HStack(spacing: 10) {
                        Button("Auto-Rahmen") {
                            ausschnitt = autoBriefRect(in: imageFrame)
                            aktualisiereNachAusschnittAenderung(aktuellerAusschnitt: ausschnitt, imageFrame: imageFrame)
                        }
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.2))
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                        Button("Zurücksetzen") {
                            ausschnitt = defaultCropRect(in: imageFrame)
                            aktualisiereNachAusschnittAenderung(aktuellerAusschnitt: ausschnitt, imageFrame: imageFrame)
                        }
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.2))
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .padding(.top, 8)

                    HStack {
                        Toggle("Kalibrier-Menü", isOn: $zeigeKalibrierMenue)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .tint(.red)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)

                    Spacer()

                    if zeigeKalibrierMenue {
                        VStack(alignment: .leading, spacing: 8) {
                            Picker("Modus", selection: $kalibrierModus) {
                                ForEach(KalibrierModus.allCases) { modus in
                                    Text(modus.rawValue).tag(modus)
                                }
                            }
                            .pickerStyle(.segmented)

                            if kalibrierModus == .referenz {
                                Text("1. Roten Punkt auf D.1 oben/links setzen. 2. Linien finden und Bild ausrichten. 3. Referenz speichern.")
                                    .font(.caption2)
                                    .foregroundColor(.white)

                                HStack(spacing: 8) {
                                    Button("Linien finden") {
                                        findeLinienUndRichteAus(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
                                    }
                                    .font(.caption2)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(Color.red.opacity(0.75))
                                    .foregroundColor(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))

                                    Button("Referenz speichern") {
                                        KFZBriefReferenzKalibrierung.save(x: referenzX, y: referenzY, x2: referenzX2, y2: referenzY2, x3: referenzX3, y3: referenzY3, x4: referenzX4, y4: referenzY4, winkel: referenzWinkel)
                                        kalibrierModus = .felder
                                        ladeOffsetRegler()
                                        aktualisiereLiveOCR(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
                                        kalibrierHinweis = "Referenz gespeichert, weiter mit Feldern"
                                    }
                                    .font(.caption2)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.18))
                                    .foregroundColor(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))

                                    Button("Referenz reset") {
                                        KFZBriefReferenzKalibrierung.reset()
                                        ladeReferenz()
                                        ausgerichtetesVorschaubild = nil
                                        kalibrierHinweis = "Referenz zurückgesetzt"
                                    }
                                    .font(.caption2)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.18))
                                    .foregroundColor(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                }

                                DisclosureGroup("Fein-Einstellung", isExpanded: .constant(false)) {
                                    HStack(spacing: 8) {
                                        Text("X")
                                            .font(.caption2)
                                            .foregroundColor(.red)
                                            .frame(width: 18, alignment: .leading)
                                        Slider(value: $referenzX, in: 0 ... 1, step: 0.001)
                                        Text(String(format: "%.3f", referenzX))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundColor(.white)
                                            .frame(width: 52, alignment: .trailing)
                                    }

                                    HStack(spacing: 8) {
                                        Text("Y")
                                            .font(.caption2)
                                            .foregroundColor(.red)
                                            .frame(width: 18, alignment: .leading)
                                        Slider(value: $referenzY, in: 0 ... 1, step: 0.001)
                                        Text(String(format: "%.3f", referenzY))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundColor(.white)
                                            .frame(width: 52, alignment: .trailing)
                                    }

                                    HStack(spacing: 8) {
                                        Text("X2")
                                            .font(.caption2)
                                            .foregroundColor(.blue)
                                            .frame(width: 18, alignment: .leading)
                                        Slider(value: $referenzX2, in: 0 ... 1, step: 0.001)
                                        Text(String(format: "%.3f", referenzX2))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundColor(.white)
                                            .frame(width: 52, alignment: .trailing)
                                    }

                                    HStack(spacing: 8) {
                                        Text("Y2")
                                            .font(.caption2)
                                            .foregroundColor(.blue)
                                            .frame(width: 18, alignment: .leading)
                                        Slider(value: $referenzY2, in: 0 ... 1, step: 0.001)
                                        Text(String(format: "%.3f", referenzY2))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundColor(.white)
                                            .frame(width: 52, alignment: .trailing)
                                    }
                                }
                                .font(.caption2)
                                .foregroundColor(.white)
                            } else {
                                HStack {
                                    Text("Feld-Kalibrierung")
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(.white)
                                    Spacer()
                                    Menu {
                                        ForEach(kalibrierFelderInReihenfolge, id: \.id) { feld in
                                            Button(feld.titel) {
                                                kalibrierFeldID = feld.id
                                            }
                                        }
                                    } label: {
                                        Text(kalibrierFelderInReihenfolge.first(where: { $0.id == kalibrierFeldID })?.titel ?? "Feld wählen")
                                            .font(.caption)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(Color.white.opacity(0.2))
                                            .foregroundColor(.white)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                    }

                                    Button("Weiter") {
                                        guard !kalibrierFelderInReihenfolge.isEmpty else { return }
                                        let ids = kalibrierFelderInReihenfolge.map(\.id)
                                        if let index = ids.firstIndex(of: kalibrierFeldID) {
                                            kalibrierFeldID = ids[min(index + 1, ids.count - 1)]
                                        } else if let first = ids.first {
                                            kalibrierFeldID = first
                                        }
                                    }
                                    .font(.caption)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.18))
                                    .foregroundColor(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                }

                                HStack(spacing: 8) {
                                    Text("X")
                                        .font(.caption2)
                                        .foregroundColor(.white)
                                        .frame(width: 18, alignment: .leading)
                                    Slider(
                                        value: $offsetX,
                                        in: (kalibrierFeldID == "erstzulassung" ? -0.60 ... 0.20 : -0.20 ... 0.20),
                                        step: 0.001
                                    )
                                    Text(String(format: "%+.3f", offsetX))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(.white)
                                        .frame(width: 52, alignment: .trailing)
                                }

                                HStack(spacing: 8) {
                                    Text("Y")
                                        .font(.caption2)
                                        .foregroundColor(.white)
                                        .frame(width: 18, alignment: .leading)
                                    Slider(value: $offsetY, in: -0.20 ... 0.20, step: 0.001)
                                    Text(String(format: "%+.3f", offsetY))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(.white)
                                        .frame(width: 52, alignment: .trailing)
                                }

                                HStack(spacing: 8) {
                                    Text("B")
                                        .font(.caption2)
                                        .foregroundColor(.white)
                                        .frame(width: 18, alignment: .leading)
                                    Slider(value: $offsetW, in: -0.10 ... 0.20, step: 0.001)
                                    Text(String(format: "%+.3f", offsetW))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(.white)
                                        .frame(width: 52, alignment: .trailing)
                                }

                                HStack(spacing: 8) {
                                    Text("H")
                                        .font(.caption2)
                                        .foregroundColor(.white)
                                        .frame(width: 18, alignment: .leading)
                                    Slider(value: $offsetH, in: -0.10 ... 0.20, step: 0.001)
                                    Text(String(format: "%+.3f", offsetH))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(.white)
                                        .frame(width: 52, alignment: .trailing)
                                }

                                Text(referenzInfoText())
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.red)

                                HStack(spacing: 8) {
                                    Button("Feld reset") {
                                        KFZBriefKalibrierung.resetOffset(feldID: kalibrierFeldID)
                                        ladeOffsetRegler()
                                        kalibrierHinweis = "Feld zurückgesetzt"
                                    }
                                    .font(.caption2)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.18))
                                    .foregroundColor(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))

                                    Button("Kalibrierung speichern") {
                                        KFZBriefKalibrierung.setOffset(feldID: kalibrierFeldID, dx: offsetX, dy: offsetY, dw: offsetW, dh: offsetH)
                                        KFZBriefReferenzKalibrierung.save(x: referenzX, y: referenzY, x2: referenzX2, y2: referenzY2, x3: referenzX3, y3: referenzY3, x4: referenzX4, y4: referenzY4, winkel: referenzWinkel)
                                        kalibrierHinweis = "Positionen gespeichert"
                                    }
                                    .font(.caption2)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(Color.green.opacity(0.45))
                                    .foregroundColor(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))

                                    Button("Export") {
                                        if let json = KFZBriefKalibrierung.exportJSON() {
                                            UIPasteboard.general.string = json
                                            kalibrierHinweis = "Kalibrierung in Zwischenablage kopiert"
                                        }
                                    }
                                    .font(.caption2)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.18))
                                    .foregroundColor(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                }

                                HStack(spacing: 8) {
                                    Text("Live OCR:")
                                        .font(.caption2)
                                        .foregroundColor(.white)
                                    if liveOCRAktiv {
                                        ProgressView()
                                            .controlSize(.small)
                                            .tint(.white)
                                    }
                                    Text(liveOCRText.isEmpty ? "-" : liveOCRText)
                                        .font(.caption2)
                                        .foregroundColor(.green)
                                        .lineLimit(2)
                                }
                            }

                            if !kalibrierHinweis.isEmpty {
                                Text(kalibrierHinweis)
                                    .font(.caption2)
                                    .foregroundColor(.green)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.42))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                    }

                    HStack(spacing: 12) {
                        Button("Abbrechen") {
                            onAbbrechen()
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.gray.opacity(0.35))
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                        Button("OCR starten") {
                            guard let zugeschnitten = aktuellesOCRBild(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
                                ?? cropImage(bild: bild, cropRect: aktuellerAusschnitt, imageFrame: imageFrame) else {
                                kalibrierHinweis = "Ausschnitt konnte nicht erstellt werden"
                                return
                            }
                            onUebernehmen(zugeschnitten)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.blue)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
                }
            }
            .onAppear {
                if ausschnitt == .zero {
                    ausschnitt = autoBriefRect(in: imageFrame)
                }
                ladeReferenz()
                ladeOffsetRegler()
                if zeigeKalibrierMenue {
                    aktualisiereNachAusschnittAenderung(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
                }
            }
            .onChange(of: kalibrierFeldID) { _, _ in
                ladeOffsetRegler()
                aktualisiereLiveOCR(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
            }
            .onChange(of: offsetX) { _, _ in
                KFZBriefKalibrierung.setOffset(feldID: kalibrierFeldID, dx: offsetX, dy: offsetY, dw: offsetW, dh: offsetH)
                aktualisiereLiveOCR(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
            }
            .onChange(of: offsetY) { _, _ in
                KFZBriefKalibrierung.setOffset(feldID: kalibrierFeldID, dx: offsetX, dy: offsetY, dw: offsetW, dh: offsetH)
                aktualisiereLiveOCR(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
            }
            .onChange(of: offsetW) { _, _ in
                KFZBriefKalibrierung.setOffset(feldID: kalibrierFeldID, dx: offsetX, dy: offsetY, dw: offsetW, dh: offsetH)
                aktualisiereLiveOCR(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
            }
            .onChange(of: offsetH) { _, _ in
                KFZBriefKalibrierung.setOffset(feldID: kalibrierFeldID, dx: offsetX, dy: offsetY, dw: offsetW, dh: offsetH)
                aktualisiereLiveOCR(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
            }
            .onChange(of: referenzX) { _, _ in
                ausgerichtetesVorschaubild = nil
            }
            .onChange(of: referenzY) { _, _ in
                ausgerichtetesVorschaubild = nil
            }
            .onChange(of: referenzWinkel) { _, _ in
                if zeigeKalibrierMenue, kalibrierModus == .referenz {
                    aktualisiereAusrichtung(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
                }
            }
            .onChange(of: referenzX2) { _, _ in
                ausgerichtetesVorschaubild = nil
            }
            .onChange(of: referenzY2) { _, _ in
                ausgerichtetesVorschaubild = nil
            }
            .onChange(of: zeigeKalibrierMenue) { _, neu in
                if neu {
                    aktualisiereNachAusschnittAenderung(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
                } else {
                    liveOCRTask?.cancel()
                    liveOCRTask = nil
                    liveOCRAktiv = false
                    liveOCRText = ""
                    ausgerichtetesVorschaubild = nil
                }
            }
            .onDisappear {
                liveOCRTask?.cancel()
            }
        }
    }

    private func ladeOffsetRegler() {
        let o = KFZBriefKalibrierung.offset(for: kalibrierFeldID)
        offsetX = o.dx
        offsetY = o.dy
        offsetW = o.dw
        offsetH = o.dh
    }

    private func ladeReferenz() {
        let referenz = KFZBriefReferenzKalibrierung.current()
        referenzX = referenz.x
        referenzY = referenz.y
        referenzX2 = referenz.x2
        referenzY2 = referenz.y2
        referenzX3 = referenz.x3
        referenzY3 = referenz.y3
        referenzX4 = referenz.x4
        referenzY4 = referenz.y4
        referenzWinkel = referenz.winkel
    }

    private func referenzpunkt(in container: CGRect) -> CGPoint? {
        CGPoint(
            x: container.minX + container.width * CGFloat(referenzX),
            y: container.minY + container.height * CGFloat(referenzY)
        )
    }

    private func referenzpunkt2(in container: CGRect) -> CGPoint? {
        CGPoint(
            x: container.minX + container.width * CGFloat(referenzX2),
            y: container.minY + container.height * CGFloat(referenzY2)
        )
    }

    private var kalibrierFelderInReihenfolge: [KFZBriefFeldDefinition] {
        let reihenfolge = [
            "brief",
            "marke",
            "typ",
            "modell",
            "hsn",
            "tsn",
            "fin",
            "karosserie",
            "farbe",
            "hubraum",
            "kraftstoff",
            "leistung",
            "erstzulassung"
        ]

        let lookup = Dictionary(uniqueKeysWithValues: KFZBriefKalibrierung.basisFelder.map { ($0.id, $0) })
        let sortiert = reihenfolge.compactMap { lookup[$0] }
        let fehlende = KFZBriefKalibrierung.basisFelder.filter { !reihenfolge.contains($0.id) }
        return sortiert + fehlende
    }

    private func referenzInfoText() -> String {
        let guides = feldGuides()
        guard let referenz = guides.first(where: { $0.id == "marke" }),
              let aktuell = guides.first(where: { $0.id == kalibrierFeldID }) else {
            return "Ref D.1 Δx: +0.000 Δy: +0.000"
        }

        let dx = aktuell.x - referenz.x
        let dy = aktuell.y - referenz.y
        return String(format: "Ref D.1 Δx: %+.3f  Δy: %+.3f", dx, dy)
    }

    private func aktualisiereNachAusschnittAenderung(aktuellerAusschnitt: CGRect, imageFrame: CGRect) {
        if zeigeKalibrierMenue, kalibrierModus == .referenz {
            aktualisiereAusrichtung(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
        }
        if zeigeKalibrierMenue, kalibrierModus == .felder {
            aktualisiereLiveOCR(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame)
        }
    }

    private func aktualisiereLiveOCR(aktuellerAusschnitt: CGRect, imageFrame: CGRect) {
        guard zeigeKalibrierMenue, kalibrierModus == .felder else { return }
        guard let feld = feldGuides().first(where: { $0.id == kalibrierFeldID }) else { return }
        guard let zuschnitt = aktuellesOCRBild(aktuellerAusschnitt: aktuellerAusschnitt, imageFrame: imageFrame) else { return }

        let zone = CGRect(x: feld.x, y: feld.y, width: feld.w, height: feld.h)
        liveOCRTask?.cancel()
        liveOCRAktiv = true

        liveOCRTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let text = KFZBriefParser.liveTextInZone(from: zuschnitt, zone: zone)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                liveOCRText = text
                liveOCRAktiv = false
            }
        }
    }

    private func aktuellesOCRBild(aktuellerAusschnitt: CGRect, imageFrame: CGRect) -> UIImage? {
        if let ausgerichtet = ausgerichtetesVorschaubild {
            return ausgerichtet
        }
        return cropImage(bild: bild, cropRect: aktuellerAusschnitt, imageFrame: imageFrame)
    }

    private func aktualisiereAusrichtung(aktuellerAusschnitt: CGRect, imageFrame: CGRect) {
        guard let zuschnitt = cropImage(bild: bild, cropRect: aktuellerAusschnitt, imageFrame: imageFrame) else { return }
        ausgerichtetesVorschaubild = rotiereBildUmReferenz(zuschnitt, winkelGrad: referenzWinkel)
    }

    private func findeLinienUndRichteAus(aktuellerAusschnitt: CGRect, imageFrame: CGRect) {
        let hatManuellePunkte = referenzX2 > referenzX + 0.05 && referenzY2 > referenzY + 0.08
        let hatVierEcken = referenzX3 > referenzX + 0.05 && referenzY4 > referenzY + 0.05
        guard let zuschnitt = cropImage(bild: bild, cropRect: aktuellerAusschnitt, imageFrame: imageFrame) else {
            kalibrierHinweis = "Ausschnitt konnte nicht erstellt werden"
            return
        }

        if hatVierEcken,
           let referenzQuad = quadAusVierReferenzpunkten(in: zuschnitt),
           let entzerrt = entzerrtesDokumentBild(aus: zuschnitt, quad: referenzQuad) {
            referenzWinkel = 0
            KFZBriefReferenzKalibrierung.save(x: referenzX, y: referenzY, x2: referenzX2, y2: referenzY2, x3: referenzX3, y3: referenzY3, x4: referenzX4, y4: referenzY4, winkel: 0)
            ausschnitt = angepasstesAusschnittRechteck(aktuellerAusschnitt, zielVerhaeltnis: 194.0 / 114.0, in: imageFrame)
            ausgerichtetesVorschaubild = entzerrt
            kalibrierHinweis = "Bild an 4 gesetzten Ecken geradegezogen"
            return
        }

        let bevorzugtObenLinks = hatManuellePunkte ? CGPoint(x: referenzX, y: referenzY) : nil
        let bevorzugtUntenRechts = hatManuellePunkte ? CGPoint(x: referenzX2, y: referenzY2) : nil

        if let quad = erkenneGruenenRahmenQuad(in: zuschnitt, bevorzugtObenLinks: bevorzugtObenLinks, bevorzugtUntenRechts: bevorzugtUntenRechts),
           let entzerrt = entzerrtesDokumentBild(aus: zuschnitt, quad: quad) {
            referenzWinkel = 0
            KFZBriefReferenzKalibrierung.save(x: referenzX, y: referenzY, x2: referenzX2, y2: referenzY2, x3: referenzX3, y3: referenzY3, x4: referenzX4, y4: referenzY4, winkel: 0)
            ausschnitt = angepasstesAusschnittRechteck(aktuellerAusschnitt, zielVerhaeltnis: 194.0 / 114.0, in: imageFrame)
            ausgerichtetesVorschaubild = entzerrt
            kalibrierHinweis = "Gruenen Rahmen erkannt und Bild geradegezogen"
            return
        }

        if let rechteck = erkenneDokumentRechteck(in: zuschnitt, bevorzugtObenLinks: bevorzugtObenLinks, bevorzugtUntenRechts: bevorzugtUntenRechts),
           let entzerrt = entzerrtesDokumentBild(aus: zuschnitt, rechteck: rechteck) {
            referenzWinkel = 0
            KFZBriefReferenzKalibrierung.save(x: referenzX, y: referenzY, x2: referenzX2, y2: referenzY2, x3: referenzX3, y3: referenzY3, x4: referenzX4, y4: referenzY4, winkel: 0)
            ausschnitt = angepasstesAusschnittRechteck(aktuellerAusschnitt, zielVerhaeltnis: 194.0 / 114.0, in: imageFrame)
            ausgerichtetesVorschaubild = entzerrt
            kalibrierHinweis = hatManuellePunkte
                ? "Dokument entzerrt, Referenzpunkte beibehalten"
                : "Dokument erkannt und gerade gezogen"
            return
        }

        if hatManuellePunkte,
           let winkel = berechneAusrichtungsWinkelAusReferenzkanten(in: zuschnitt) {
            referenzWinkel = winkel
            KFZBriefReferenzKalibrierung.save(x: referenzX, y: referenzY, x2: referenzX2, y2: referenzY2, x3: referenzX3, y3: referenzY3, x4: referenzX4, y4: referenzY4, winkel: winkel)
            ausgerichtetesVorschaubild = rotiereBildUmReferenz(zuschnitt, winkelGrad: winkel)
            kalibrierHinweis = "Ausrichtung aus oberer und unterer Kante aktualisiert"
            return
        }

        guard let analyse = analysiereReferenzlinien(in: zuschnitt) else {
            kalibrierHinweis = "Referenzlinien nicht erkannt"
            return
        }

        if !hatManuellePunkte {
            referenzX = analyse.x
            referenzY = analyse.y
            referenzX2 = analyse.x2
            referenzY2 = analyse.y2
        }
        referenzWinkel = analyse.winkel
        KFZBriefReferenzKalibrierung.save(x: referenzX, y: referenzY, x2: referenzX2, y2: referenzY2, x3: referenzX3, y3: referenzY3, x4: referenzX4, y4: referenzY4, winkel: analyse.winkel)
        ausgerichtetesVorschaubild = rotiereBildUmReferenz(zuschnitt, winkelGrad: analyse.winkel)
        kalibrierHinweis = hatManuellePunkte
            ? "Ausrichtung aktualisiert, Referenzpunkte beibehalten"
            : "Referenz erkannt und Ausrichtung aktualisiert"
    }

    private func quadAusVierReferenzpunkten(in image: UIImage) -> RahmenQuad? {
        let normalized = normalizedImage(image)
        guard let cg = normalized.cgImage else { return nil }

        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        guard w > 1, h > 1 else { return nil }

        let tl = CGPoint(x: CGFloat(referenzX) * w, y: CGFloat(referenzY) * h)
        let br = CGPoint(x: CGFloat(referenzX2) * w, y: CGFloat(referenzY2) * h)
        let tr = CGPoint(x: CGFloat(referenzX3) * w, y: CGFloat(referenzY3) * h)
        let bl = CGPoint(x: CGFloat(referenzX4) * w, y: CGFloat(referenzY4) * h)

        guard tr.x > tl.x + 30,
              br.x > bl.x + 30,
              bl.y > tl.y + 30,
              br.y > tr.y + 30,
              tr.y < bl.y,
              tl.x < br.x,
              tl.y < br.y else { return nil }

        return RahmenQuad(topLeft: tl, topRight: tr, bottomLeft: bl, bottomRight: br)
    }

    private func erkenneQuadAusGesetztenEcken(in image: UIImage) -> RahmenQuad? {
        guard let cg = normalizedImage(image).cgImage,
              let daten = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(daten) else { return nil }

        let width = cg.width
        let height = cg.height
        let bytesPerRow = cg.bytesPerRow

        let topLeft = CGPoint(x: CGFloat(referenzX) * CGFloat(width), y: CGFloat(referenzY) * CGFloat(height))
        let bottomRight = CGPoint(x: CGFloat(referenzX2) * CGFloat(width), y: CGFloat(referenzY2) * CGFloat(height))

        guard bottomRight.x - topLeft.x > 40, bottomRight.y - topLeft.y > 40 else { return nil }

        func rgb(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let off = y * bytesPerRow + x * 4
            return (Double(bytes[off]), Double(bytes[off + 1]), Double(bytes[off + 2]))
        }

        func greenStrength(_ x: Int, _ y: Int) -> Double {
            let (r, g, b) = rgb(x, y)
            return g - 0.7 * r - 0.6 * b
        }

        func sammleHorizontalePunkte(nahe anchor: CGPoint, richtung: ClosedRange<Int>) -> [CGPoint] {
            let radius = max(8, height / 45)
            let yCenter = Int(anchor.y)
            let yMin = max(1, yCenter - radius)
            let yMax = min(height - 2, yCenter + radius)
            var punkte: [CGPoint] = []

            for x in stride(from: richtung.lowerBound, through: richtung.upperBound, by: 4) {
                var bestY = yCenter
                var bestS = -1e9
                for y in yMin...yMax {
                    let s = greenStrength(x, y)
                    if s > bestS {
                        bestS = s
                        bestY = y
                    }
                }
                if bestS > 6 {
                    punkte.append(CGPoint(x: x, y: bestY))
                }
            }
            return punkte
        }

        func sammleVertikalePunkte(nahe anchor: CGPoint, richtung: ClosedRange<Int>) -> [CGPoint] {
            let radius = max(8, width / 45)
            let xCenter = Int(anchor.x)
            let xMin = max(1, xCenter - radius)
            let xMax = min(width - 2, xCenter + radius)
            var punkte: [CGPoint] = []

            for y in stride(from: richtung.lowerBound, through: richtung.upperBound, by: 4) {
                var bestX = xCenter
                var bestS = -1e9
                for x in xMin...xMax {
                    let s = greenStrength(x, y)
                    if s > bestS {
                        bestS = s
                        bestX = x
                    }
                }
                if bestS > 6 {
                    punkte.append(CGPoint(x: bestX, y: y))
                }
            }
            return punkte
        }

        func fitHorizontaleSteigung(_ pts: [CGPoint]) -> Double? {
            guard pts.count >= 8 else { return nil }
            let n = Double(pts.count)
            let meanX = pts.reduce(0.0) { $0 + Double($1.x) } / n
            let meanY = pts.reduce(0.0) { $0 + Double($1.y) } / n
            var num = 0.0
            var den = 0.0
            for p in pts {
                let dx = Double(p.x) - meanX
                let dy = Double(p.y) - meanY
                num += dx * dy
                den += dx * dx
            }
            guard den > 1e-6 else { return nil }
            return num / den
        }

        func fitVertikaleSteigung(_ pts: [CGPoint]) -> Double? {
            guard pts.count >= 8 else { return nil }
            let n = Double(pts.count)
            let meanX = pts.reduce(0.0) { $0 + Double($1.x) } / n
            let meanY = pts.reduce(0.0) { $0 + Double($1.y) } / n
            var num = 0.0
            var den = 0.0
            for p in pts {
                let dx = Double(p.x) - meanX
                let dy = Double(p.y) - meanY
                num += dy * dx
                den += dy * dy
            }
            guard den > 1e-6 else { return nil }
            return num / den
        }

        func intersection(topOrBottom slopeYFromX: Double, pointOnHorizontal: CGPoint, leftOrRight slopeXFromY: Double, pointOnVertical: CGPoint) -> CGPoint? {
            let bH = Double(pointOnHorizontal.y) - slopeYFromX * Double(pointOnHorizontal.x)
            let bV = Double(pointOnVertical.x) - slopeXFromY * Double(pointOnVertical.y)
            let denom = 1.0 - slopeYFromX * slopeXFromY
            guard abs(denom) > 1e-5 else { return nil }
            let y = (slopeYFromX * bV + bH) / denom
            let x = slopeXFromY * y + bV
            return CGPoint(x: x, y: y)
        }

        let minX = max(1, Int(topLeft.x))
        let maxX = min(width - 2, Int(bottomRight.x))
        let minY = max(1, Int(topLeft.y))
        let maxY = min(height - 2, Int(bottomRight.y))

        let topPoints = sammleHorizontalePunkte(nahe: topLeft, richtung: minX...maxX)
        let bottomPoints = sammleHorizontalePunkte(nahe: bottomRight, richtung: minX...maxX)
        let leftPoints = sammleVertikalePunkte(nahe: topLeft, richtung: minY...maxY)
        let rightPoints = sammleVertikalePunkte(nahe: bottomRight, richtung: minY...maxY)

        guard let topSlope = fitHorizontaleSteigung(topPoints),
              let bottomSlope = fitHorizontaleSteigung(bottomPoints),
              let leftSlope = fitVertikaleSteigung(leftPoints),
              let rightSlope = fitVertikaleSteigung(rightPoints),
              let topRight = intersection(topOrBottom: topSlope, pointOnHorizontal: topLeft, leftOrRight: rightSlope, pointOnVertical: bottomRight),
              let bottomLeft = intersection(topOrBottom: bottomSlope, pointOnHorizontal: bottomRight, leftOrRight: leftSlope, pointOnVertical: topLeft) else { return nil }

        return RahmenQuad(topLeft: topLeft, topRight: topRight, bottomLeft: bottomLeft, bottomRight: bottomRight)
    }

    private func findeObereLinkeGruenEcke(in image: UIImage, erwartetX: Double, erwartetY: Double) -> CGPoint? {
        guard let cg = normalizedImage(image).cgImage,
              let daten = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(daten) else { return nil }

        let width = cg.width
        let height = cg.height
        let bytesPerRow = cg.bytesPerRow

        let targetX = Int(Double(width) * erwartetX)
        let targetY = Int(Double(height) * erwartetY)

        let searchRadiusX = max(24, width / 8)
        let searchRadiusY = max(24, height / 8)
        let minX = max(2, targetX - searchRadiusX)
        let maxX = min(width - 3, targetX + searchRadiusX)
        let minY = max(2, targetY - searchRadiusY)
        let maxY = min(height - 3, targetY + searchRadiusY)

        guard minX < maxX, minY < maxY else { return nil }

        func rgb(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let off = y * bytesPerRow + x * 4
            return (Double(bytes[off]), Double(bytes[off + 1]), Double(bytes[off + 2]))
        }

        func greenStrength(_ x: Int, _ y: Int) -> Double {
            let (r, g, b) = rgb(x, y)
            return g - max(r, b)
        }

        var bestScore = -1.0
        var bestPoint = CGPoint(x: targetX, y: targetY)
        let runX = max(20, width / 6)
        let runY = max(20, height / 6)

        for y in stride(from: minY, through: maxY, by: 2) {
            for x in stride(from: minX, through: maxX, by: 2) {
                let s0 = greenStrength(x, y)
                if s0 < 8 { continue }

                var hScore = 0.0
                var vScore = 0.0

                let hxMax = min(width - 2, x + runX)
                let vyMax = min(height - 2, y + runY)

                for hx in stride(from: x, through: hxMax, by: 3) {
                    hScore += max(0, greenStrength(hx, y))
                }
                for vy in stride(from: y, through: vyMax, by: 3) {
                    vScore += max(0, greenStrength(x, vy))
                }

                let score = s0 * 2 + hScore + vScore
                if score > bestScore {
                    bestScore = score
                    bestPoint = CGPoint(x: x, y: y)
                }
            }
        }

        guard bestScore > 100 else { return nil }
        return CGPoint(x: bestPoint.x / CGFloat(width), y: bestPoint.y / CGFloat(height))
    }

    private func erkenneDokumentRechteck(in image: UIImage, bevorzugtObenLinks: CGPoint?, bevorzugtUntenRechts: CGPoint?) -> VNRectangleObservation? {
        guard let cg = normalizedImage(image).cgImage else { return nil }

        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 12
        request.minimumConfidence = 0.45
        request.minimumSize = 0.35
        request.minimumAspectRatio = 0.55
        request.maximumAspectRatio = 1.9
        request.quadratureTolerance = 18

        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try? handler.perform([request])

        guard let beobachtungen = request.results, !beobachtungen.isEmpty else { return nil }

        func abstand(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            let dx = a.x - b.x
            let dy = a.y - b.y
            return sqrt(dx * dx + dy * dy)
        }

        return beobachtungen.max { lhs, rhs in
            func score(for rechteck: VNRectangleObservation) -> CGFloat {
                let flaeche = rechteck.boundingBox.width * rechteck.boundingBox.height
                var score = flaeche * CGFloat(rechteck.confidence)

                if let bevorzugtObenLinks {
                    let obenLinks = CGPoint(x: rechteck.topLeft.x, y: 1 - rechteck.topLeft.y)
                    score -= abstand(obenLinks, bevorzugtObenLinks) * 0.6
                }

                if let bevorzugtUntenRechts {
                    let untenRechts = CGPoint(x: rechteck.bottomRight.x, y: 1 - rechteck.bottomRight.y)
                    score -= abstand(untenRechts, bevorzugtUntenRechts) * 0.6
                }

                return score
            }

            return score(for: lhs) < score(for: rhs)
        }
    }

    private func entzerrtesDokumentBild(aus image: UIImage, rechteck: VNRectangleObservation) -> UIImage? {
        let normalized = normalizedImage(image)
        guard let cg = normalized.cgImage else { return nil }

        let ciImage = CIImage(cgImage: cg)
        let width = ciImage.extent.width
        let height = ciImage.extent.height

        let filter = CIFilter(name: "CIPerspectiveCorrection")
        filter?.setValue(ciImage, forKey: kCIInputImageKey)
        filter?.setValue(CIVector(cgPoint: CGPoint(x: rechteck.topLeft.x * width, y: rechteck.topLeft.y * height)), forKey: "inputTopLeft")
        filter?.setValue(CIVector(cgPoint: CGPoint(x: rechteck.topRight.x * width, y: rechteck.topRight.y * height)), forKey: "inputTopRight")
        filter?.setValue(CIVector(cgPoint: CGPoint(x: rechteck.bottomLeft.x * width, y: rechteck.bottomLeft.y * height)), forKey: "inputBottomLeft")
        filter?.setValue(CIVector(cgPoint: CGPoint(x: rechteck.bottomRight.x * width, y: rechteck.bottomRight.y * height)), forKey: "inputBottomRight")

        guard let output = filter?.outputImage else { return nil }

        let context = CIContext()
        let extent = output.extent.integral
        guard let corrected = context.createCGImage(output, from: extent) else { return nil }

        let result = UIImage(cgImage: corrected, scale: normalized.scale, orientation: .up)
        return zugeschnittenAufSeitenverhaeltnis(result, zielVerhaeltnis: 194.0 / 114.0)
    }

    private func entzerrtesDokumentBild(aus image: UIImage, quad: RahmenQuad) -> UIImage? {
        let normalized = normalizedImage(image)
        guard let cg = normalized.cgImage else { return nil }

        let ciImage = CIImage(cgImage: cg)
        let height = ciImage.extent.height

        func toCI(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x, y: height - p.y)
        }

        let filter = CIFilter(name: "CIPerspectiveCorrection")
        filter?.setValue(ciImage, forKey: kCIInputImageKey)
        filter?.setValue(CIVector(cgPoint: toCI(quad.topLeft)), forKey: "inputTopLeft")
        filter?.setValue(CIVector(cgPoint: toCI(quad.topRight)), forKey: "inputTopRight")
        filter?.setValue(CIVector(cgPoint: toCI(quad.bottomLeft)), forKey: "inputBottomLeft")
        filter?.setValue(CIVector(cgPoint: toCI(quad.bottomRight)), forKey: "inputBottomRight")

        guard let output = filter?.outputImage else { return nil }

        let context = CIContext()
        let extent = output.extent.integral
        guard let corrected = context.createCGImage(output, from: extent) else { return nil }

        let result = UIImage(cgImage: corrected, scale: normalized.scale, orientation: .up)
        return zugeschnittenAufSeitenverhaeltnis(result, zielVerhaeltnis: 194.0 / 114.0)
    }

    private func zugeschnittenAufSeitenverhaeltnis(_ image: UIImage, zielVerhaeltnis: CGFloat) -> UIImage? {
        let normalized = normalizedImage(image)
        guard let cg = normalized.cgImage else { return nil }

        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        guard w > 1, h > 1, zielVerhaeltnis > 0 else { return image }

        let aktuell = w / h
        var crop = CGRect(x: 0, y: 0, width: w, height: h)

        if aktuell > zielVerhaeltnis {
            let neueBreite = h * zielVerhaeltnis
            crop.origin.x = (w - neueBreite) / 2
            crop.size.width = neueBreite
        } else {
            let neueHoehe = w / zielVerhaeltnis
            crop.origin.y = (h - neueHoehe) / 2
            crop.size.height = neueHoehe
        }

        let integral = crop.integral
        guard let cropped = cg.cropping(to: integral) else { return image }
        return UIImage(cgImage: cropped, scale: normalized.scale, orientation: .up)
    }

    private func angepasstesAusschnittRechteck(_ rect: CGRect, zielVerhaeltnis: CGFloat, in bounds: CGRect) -> CGRect {
        guard zielVerhaeltnis > 0 else { return clampedRect(rect, in: bounds) }

        let center = CGPoint(x: rect.midX, y: rect.midY)
        var width = rect.width
        var height = width / zielVerhaeltnis

        if height > bounds.height {
            height = min(rect.height, bounds.height)
            width = height * zielVerhaeltnis
        }

        if width > bounds.width {
            width = min(rect.width, bounds.width)
            height = width / zielVerhaeltnis
        }

        let newRect = CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
        return clampedRect(newRect, in: bounds)
    }

    private func erkenneGruenenRahmenQuad(in image: UIImage, bevorzugtObenLinks: CGPoint?, bevorzugtUntenRechts: CGPoint?) -> RahmenQuad? {
        guard let cg = normalizedImage(image).cgImage,
              let daten = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(daten) else { return nil }

        let width = cg.width
        let height = cg.height
        let bytesPerRow = cg.bytesPerRow

        if width < 200 || height < 200 { return nil }

        func rgb(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let off = y * bytesPerRow + x * 4
            let r = Double(bytes[off])
            let g = Double(bytes[off + 1])
            let b = Double(bytes[off + 2])
            return (r, g, b)
        }

        func greenStrength(_ x: Int, _ y: Int) -> Double {
            let (r, g, b) = rgb(x, y)
            return g - 0.7 * r - 0.6 * b
        }

        func isGreen(_ x: Int, _ y: Int) -> Bool {
            let (r, g, b) = rgb(x, y)
            let s = g - max(r, b)
            return g > 70 && s > 10 && greenStrength(x, y) > 6
        }

        var rowScore = Array(repeating: 0, count: height)
        for y in stride(from: 0, to: height, by: 2) {
            var c = 0
            for x in stride(from: 0, to: width, by: 2) {
                if isGreen(x, y) { c += 1 }
            }
            rowScore[y] = c
        }

        var colScore = Array(repeating: 0, count: width)
        for x in stride(from: 0, to: width, by: 2) {
            var c = 0
            for y in stride(from: 0, to: height, by: 2) {
                if isGreen(x, y) { c += 1 }
            }
            colScore[x] = c
        }

        let minRowScore = max(18, width / 22)
        let minColScore = max(18, height / 22)

        func clampedRange(center: Int, radius: Int, minBound: Int, maxBound: Int) -> Range<Int> {
            let lower = max(minBound, center - radius)
            let upper = min(maxBound, center + radius)
            if lower >= upper { return minBound..<max(minBound + 1, maxBound) }
            return lower..<upper
        }

        let topRange: Range<Int>
        let bottomRange: Range<Int>
        let leftRange: Range<Int>
        let rightRange: Range<Int>

        if let bevorzugtObenLinks, let bevorzugtUntenRechts {
            let prefTopY = Int(CGFloat(height) * bevorzugtObenLinks.y)
            let prefBottomY = Int(CGFloat(height) * bevorzugtUntenRechts.y)
            let prefLeftX = Int(CGFloat(width) * bevorzugtObenLinks.x)
            let prefRightX = Int(CGFloat(width) * bevorzugtUntenRechts.x)

            let yRadius = max(18, height / 10)
            let xRadius = max(18, width / 10)

            topRange = clampedRange(center: prefTopY, radius: yRadius, minBound: 0, maxBound: max(1, height / 2))
            bottomRange = clampedRange(center: prefBottomY, radius: yRadius, minBound: max(1, height / 2), maxBound: height)
            leftRange = clampedRange(center: prefLeftX, radius: xRadius, minBound: 0, maxBound: max(1, width / 2))
            rightRange = clampedRange(center: prefRightX, radius: xRadius, minBound: max(1, width / 2), maxBound: width)
        } else {
            topRange = 0..<(height / 2)
            bottomRange = (height / 2)..<height
            leftRange = 0..<(width / 2)
            rightRange = (width / 2)..<width
        }

        let topY = topRange.max(by: { rowScore[$0] < rowScore[$1] })
        let bottomY = bottomRange.max(by: { rowScore[$0] < rowScore[$1] })
        let leftX = leftRange.max(by: { colScore[$0] < colScore[$1] })
        let rightX = rightRange.max(by: { colScore[$0] < colScore[$1] })

        guard let topY, let bottomY, let leftX, let rightX,
              rowScore[topY] >= minRowScore,
              rowScore[bottomY] >= minRowScore,
              colScore[leftX] >= minColScore,
              colScore[rightX] >= minColScore else { return nil }

        let yBand = max(8, height / 40)
        let xBand = max(8, width / 40)

        func topBottomPoints(around yTarget: Int) -> [CGPoint] {
            let yMin = max(1, yTarget - yBand)
            let yMax = min(height - 2, yTarget + yBand)
            var pts: [CGPoint] = []
            for x in stride(from: max(1, leftX - xBand), through: min(width - 2, rightX + xBand), by: 3) {
                var bestY = yTarget
                var bestS = -1e9
                for y in yMin...yMax {
                    let s = greenStrength(x, y)
                    if s > bestS {
                        bestS = s
                        bestY = y
                    }
                }
                if bestS > 6 { pts.append(CGPoint(x: x, y: bestY)) }
            }
            return pts
        }

        func leftRightPoints(around xTarget: Int) -> [CGPoint] {
            let xMin = max(1, xTarget - xBand)
            let xMax = min(width - 2, xTarget + xBand)
            var pts: [CGPoint] = []
            for y in stride(from: max(1, topY - yBand), through: min(height - 2, bottomY + yBand), by: 3) {
                var bestX = xTarget
                var bestS = -1e9
                for x in xMin...xMax {
                    let s = greenStrength(x, y)
                    if s > bestS {
                        bestS = s
                        bestX = x
                    }
                }
                if bestS > 6 { pts.append(CGPoint(x: bestX, y: y)) }
            }
            return pts
        }

        func fitYfromX(_ pts: [CGPoint]) -> (m: Double, b: Double)? {
            guard pts.count >= 10 else { return nil }
            let n = Double(pts.count)
            let sx = pts.reduce(0.0) { $0 + Double($1.x) }
            let sy = pts.reduce(0.0) { $0 + Double($1.y) }
            let mx = sx / n
            let my = sy / n
            var num = 0.0
            var den = 0.0
            for p in pts {
                let dx = Double(p.x) - mx
                let dy = Double(p.y) - my
                num += dx * dy
                den += dx * dx
            }
            guard den > 1e-6 else { return nil }
            let m = num / den
            return (m, my - m * mx)
        }

        func fitXfromY(_ pts: [CGPoint]) -> (m: Double, b: Double)? {
            guard pts.count >= 10 else { return nil }
            let n = Double(pts.count)
            let sx = pts.reduce(0.0) { $0 + Double($1.x) }
            let sy = pts.reduce(0.0) { $0 + Double($1.y) }
            let mx = sx / n
            let my = sy / n
            var num = 0.0
            var den = 0.0
            for p in pts {
                let dx = Double(p.x) - mx
                let dy = Double(p.y) - my
                num += dy * dx
                den += dy * dy
            }
            guard den > 1e-6 else { return nil }
            let m = num / den
            return (m, mx - m * my)
        }

        func intersection(h: (m: Double, b: Double), v: (m: Double, b: Double)) -> CGPoint? {
            let denom = 1.0 - h.m * v.m
            guard abs(denom) > 1e-4 else { return nil }
            let y = (h.m * v.b + h.b) / denom
            let x = v.m * y + v.b
            return CGPoint(x: x, y: y)
        }

        guard let topLine = fitYfromX(topBottomPoints(around: topY)),
              let bottomLine = fitYfromX(topBottomPoints(around: bottomY)),
              let leftLine = fitXfromY(leftRightPoints(around: leftX)),
              let rightLine = fitXfromY(leftRightPoints(around: rightX)),
              let tl = intersection(h: topLine, v: leftLine),
              let tr = intersection(h: topLine, v: rightLine),
              let bl = intersection(h: bottomLine, v: leftLine),
              let br = intersection(h: bottomLine, v: rightLine) else { return nil }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        for p in [tl, tr, bl, br] {
            if !bounds.insetBy(dx: -6, dy: -6).contains(p) { return nil }
        }

        let approxW = hypot(tr.x - tl.x, tr.y - tl.y)
        let approxH = hypot(bl.x - tl.x, bl.y - tl.y)
        if approxW < CGFloat(width) * 0.35 || approxH < CGFloat(height) * 0.30 { return nil }

        return RahmenQuad(topLeft: tl, topRight: tr, bottomLeft: bl, bottomRight: br)
    }

    private func rotiereBildUmReferenz(_ image: UIImage, winkelGrad: Double) -> UIImage? {
        let normalized = normalizedImage(image)
        let angle = CGFloat(-winkelGrad * .pi / 180)
        let anchor = CGPoint(x: normalized.size.width * CGFloat(referenzX), y: normalized.size.height * CGFloat(referenzY))
        let renderer = UIGraphicsImageRenderer(size: normalized.size)
        return renderer.image { context in
            let cg = context.cgContext
            cg.translateBy(x: anchor.x, y: anchor.y)
            cg.rotate(by: angle)
            cg.translateBy(x: -anchor.x, y: -anchor.y)
            normalized.draw(in: CGRect(origin: .zero, size: normalized.size))
        }
    }

    private func berechneAusrichtungsWinkelAusReferenzkanten(in image: UIImage) -> Double? {
        guard let cg = normalizedImage(image).cgImage,
              let daten = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(daten) else { return nil }

        let width = cg.width
        let height = cg.height
        let bytesPerRow = cg.bytesPerRow

        let minX = max(2, Int(Double(width) * min(referenzX, referenzX2)))
        let maxX = min(width - 3, Int(Double(width) * max(referenzX, referenzX2)))
        guard maxX - minX > 40 else { return nil }

        func gray(_ x: Int, _ y: Int) -> Double {
            let offset = y * bytesPerRow + x * 4
            let r = Double(bytes[offset])
            let g = Double(bytes[offset + 1])
            let b = Double(bytes[offset + 2])
            return (r + g + b) / 3
        }

        func findeKantenpunkte(um zielY: Int) -> [CGPoint] {
            let radius = max(10, Int(Double(height) * 0.025))
            let yMin = max(1, zielY - radius)
            let yMax = min(height - 2, zielY + radius)
            var punkte: [CGPoint] = []

            for x in stride(from: minX, through: maxX, by: 4) {
                var besterY = zielY
                var besteStaerke = 0.0
                for y in yMin...yMax {
                    let staerke = abs(gray(x, y + 1) - gray(x, y - 1))
                    if staerke > besteStaerke {
                        besteStaerke = staerke
                        besterY = y
                    }
                }

                if besteStaerke > 12 {
                    punkte.append(CGPoint(x: x, y: besterY))
                }
            }

            return punkte
        }

        func regressionsWinkel(aus punkte: [CGPoint]) -> Double? {
            guard punkte.count >= 8 else { return nil }

            let n = Double(punkte.count)
            let sumX = punkte.reduce(0.0) { $0 + Double($1.x) }
            let sumY = punkte.reduce(0.0) { $0 + Double($1.y) }
            let meanX = sumX / n
            let meanY = sumY / n

            var num = 0.0
            var den = 0.0
            for punkt in punkte {
                let dx = Double(punkt.x) - meanX
                let dy = Double(punkt.y) - meanY
                num += dx * dy
                den += dx * dx
            }

            guard den > 0 else { return nil }
            let steigung = num / den
            let winkelGrad = atan(steigung) * 180 / .pi
            return -winkelGrad
        }

        let topY = Int(Double(height) * referenzY)
        let bottomY = Int(Double(height) * referenzY2)

        let oberePunkte = findeKantenpunkte(um: topY)
        let unterePunkte = findeKantenpunkte(um: bottomY)

        let winkelOben = regressionsWinkel(aus: oberePunkte)
        let winkelUnten = regressionsWinkel(aus: unterePunkte)

        switch (winkelOben, winkelUnten) {
        case let (.some(oben), .some(unten)):
            return (oben + unten) / 2
        case let (.some(oben), .none):
            return oben
        case let (.none, .some(unten)):
            return unten
        default:
            return nil
        }
    }

    private func analysiereReferenzlinien(in image: UIImage) -> (x: Double, y: Double, x2: Double, y2: Double, winkel: Double)? {
        guard let cg = normalizedImage(image).cgImage,
              let daten = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(daten) else { return nil }

        let width = cg.width
        let height = cg.height
        let bytesPerRow = cg.bytesPerRow

        func isGrayscale(x: Int, y: Int) -> Double {
            guard x >= 0, x < width, y >= 0, y < height else { return 128 }
            let offset = y * bytesPerRow + x * 4
            let r = Double(bytes[offset])
            let g = Double(bytes[offset + 1])
            let b = Double(bytes[offset + 2])
            return (r + g + b) / 3
        }

        func erkenneKante(x: Int, y: Int) -> Double {
            let gx_minus = isGrayscale(x: x - 1, y: y)
            let gx_plus = isGrayscale(x: x + 1, y: y)
            let gy_minus = isGrayscale(x: x, y: y - 1)
            let gy_plus = isGrayscale(x: x, y: y + 1)

            let sobelX = (gx_plus - gx_minus) / 2
            let sobelY = (gy_plus - gy_minus) / 2
            return sqrt(sobelX * sobelX + sobelY * sobelY)
        }

        let suchStartX = Int(Double(width) * 0.1)
        let suchEndX = Int(Double(width) * 0.4)
        let suchStartY = Int(Double(height) * 0.05)
        let suchEndY = Int(Double(height) * 0.35)

        var vertikaleLiniePunkte: [(x: Int, stärke: Double)] = []
        for x in suchStartX...suchEndX {
            var totalStärke: Double = 0
            var count: Double = 0
            for y in suchStartY...suchEndY {
                totalStärke += erkenneKante(x: x, y: y)
                count += 1
            }
            let durchschnitt = count > 0 ? totalStärke / count : 0
            if durchschnitt > 10 {
                vertikaleLiniePunkte.append((x: x, stärke: durchschnitt))
            }
        }

        var horizontaleLiniePunkte: [(y: Int, stärke: Double)] = []
        for y in suchStartY...suchEndY {
            var totalStärke: Double = 0
            var count: Double = 0
            for x in suchStartX...suchEndX {
                totalStärke += erkenneKante(x: x, y: y)
                count += 1
            }
            let durchschnitt = count > 0 ? totalStärke / count : 0
            if durchschnitt > 10 {
                horizontaleLiniePunkte.append((y: y, stärke: durchschnitt))
            }
        }

        guard let besteVertikaleLinie = vertikaleLiniePunkte.max(by: { $0.stärke < $1.stärke }),
              let besteHorizontaleLinie = horizontaleLiniePunkte.max(by: { $0.stärke < $1.stärke }) else {
            return nil
        }

        let refX = Double(besteVertikaleLinie.x) / Double(width)
        let refY = Double(besteHorizontaleLinie.y) / Double(height)

        let ref2X = min(refX + 0.3, 0.95)
        let ref2Y = min(refY + 0.35, 0.90)

        var besterWinkel = 0.0
        var besteKovarianzen: Double = 0
        for testWinkel in stride(from: -2.0, through: 2.0, by: 0.1) {
            let angle = testWinkel * .pi / 180

            let erweiterteStartX = max(besteVertikaleLinie.x - 20, 0)
            let erweiterteEndX = min(besteVertikaleLinie.x + 20, width - 1)
            let erweiterteStartY = max(besteHorizontaleLinie.y - 20, 0)
            let erweiterteEndY = min(besteHorizontaleLinie.y + 20, height - 1)

            var vertikaleSumme: Double = 0
            for x in erweiterteStartX...erweiterteEndX {
                let d = abs(Double(x) - Double(besteVertikaleLinie.x))
                for y in erweiterteStartY...erweiterteEndY {
                    let kante = erkenneKante(x: x, y: y)
                    if kante > 5 {
                        vertikaleSumme += kante * cos(angle) * (1 - d / 20)
                    }
                }
            }

            var horizontaleSumme: Double = 0
            for y in erweiterteStartY...erweiterteEndY {
                let d = abs(Double(y) - Double(besteHorizontaleLinie.y))
                for x in erweiterteStartX...erweiterteEndX {
                    let kante = erkenneKante(x: x, y: y)
                    if kante > 5 {
                        horizontaleSumme += kante * sin(angle) * (1 - d / 20)
                    }
                }
            }

            if vertikaleSumme + horizontaleSumme > besteKovarianzen {
                besteKovarianzen = vertikaleSumme + horizontaleSumme
                besterWinkel = testWinkel
            }
        }

        return (
            x: refX,
            y: refY,
            x2: ref2X,
            y2: ref2Y,
            winkel: besterWinkel
        )
    }

    private func defaultCropRect(in imageFrame: CGRect) -> CGRect {
        let width = imageFrame.width * 0.88
        let height = min(imageFrame.height * 0.62, width * 0.72)
        return CGRect(
            x: imageFrame.midX - width / 2,
            y: imageFrame.midY - height / 2,
            width: width,
            height: height
        )
    }

    private func autoBriefRect(in imageFrame: CGRect) -> CGRect {
        if let erkannt = erkenneDokumentRect(in: imageFrame) {
            return clampedRect(erkannt.insetBy(dx: -8, dy: -8), in: imageFrame)
        }
        return defaultCropRect(in: imageFrame)
    }

    private func erkenneDokumentRect(in imageFrame: CGRect) -> CGRect? {
        guard let cg = normalizedImage(bild).cgImage else { return nil }

        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 8
        request.minimumConfidence = 0.35
        request.minimumAspectRatio = 0.45
        request.maximumAspectRatio = 1.9
        request.minimumSize = 0.20
        request.quadratureTolerance = 25

        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try? handler.perform([request])

        guard let beobachtungen = request.results, !beobachtungen.isEmpty else { return nil }

        let beste = beobachtungen.max { a, b in
            let scoreA = a.boundingBox.width * a.boundingBox.height * CGFloat(a.confidence)
            let scoreB = b.boundingBox.width * b.boundingBox.height * CGFloat(b.confidence)
            return scoreA < scoreB
        }

        guard let box = beste?.boundingBox else { return nil }

        let x = imageFrame.minX + imageFrame.width * box.minX
        let y = imageFrame.minY + imageFrame.height * (1 - box.maxY)
        let w = imageFrame.width * box.width
        let h = imageFrame.height * box.height
        let rect = CGRect(x: x, y: y, width: w, height: h)

        guard rect.width > imageFrame.width * 0.25, rect.height > imageFrame.height * 0.25 else { return nil }
        return rect
    }

    private func aspectFitRect(for imageSize: CGSize, in containerSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: containerSize) }
        let imageRatio = imageSize.width / imageSize.height
        let containerRatio = containerSize.width / containerSize.height

        if imageRatio > containerRatio {
            let width = containerSize.width
            let height = width / imageRatio
            return CGRect(x: 0, y: (containerSize.height - height) / 2, width: width, height: height)
        } else {
            let height = containerSize.height
            let width = height * imageRatio
            return CGRect(x: (containerSize.width - width) / 2, y: 0, width: width, height: height)
        }
    }

    private func clampedRect(_ rect: CGRect, in bounds: CGRect) -> CGRect {
        var next = rect
        next.origin.x = min(max(next.origin.x, bounds.minX), bounds.maxX - next.width)
        next.origin.y = min(max(next.origin.y, bounds.minY), bounds.maxY - next.height)
        return next
    }

    private func feldGuides() -> [FeldGuide] {
        KFZBriefKalibrierung.resolvedFelder().map {
            FeldGuide(id: $0.id, titel: $0.titel, x: $0.x, y: $0.y, w: $0.w, h: $0.h)
        }
    }

    private func cropImage(bild: UIImage, cropRect: CGRect, imageFrame: CGRect) -> UIImage? {
        let normalized = normalizedImage(bild)
        guard let cg = normalized.cgImage else { return nil }

        let scaleX = normalized.size.width / imageFrame.width
        let scaleY = normalized.size.height / imageFrame.height

        let x = (cropRect.minX - imageFrame.minX) * scaleX
        let y = (cropRect.minY - imageFrame.minY) * scaleY
        let w = cropRect.width * scaleX
        let h = cropRect.height * scaleY

        let pixelScaleX = CGFloat(cg.width) / normalized.size.width
        let pixelScaleY = CGFloat(cg.height) / normalized.size.height
        let rawPixelRect = CGRect(x: x * pixelScaleX, y: y * pixelScaleY, width: w * pixelScaleX, height: h * pixelScaleY)
        let imageBounds = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        let pixelRect = rawPixelRect.intersection(imageBounds).integral

        guard pixelRect.width > 1, pixelRect.height > 1 else { return nil }

        guard let cropped = cg.cropping(to: pixelRect) else { return nil }
        return UIImage(cgImage: cropped, scale: normalized.scale, orientation: .up)
    }

    private func normalizedImage(_ image: UIImage) -> UIImage {
        if image.imageOrientation == .up { return image }
        let renderer = UIGraphicsImageRenderer(size: image.size)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }
}

private extension KFZBriefAusschnittView.FeldGuide {
    func rect(in container: CGRect) -> CGRect {
        CGRect(
            x: container.minX + container.width * x,
            y: container.minY + container.height * y,
            width: container.width * w,
            height: container.height * h
        )
    }
}

struct KFZOCRErgebnisView: View {
    let erkannte: KFZBriefDaten
    let onNeuAusschnitt: (() -> Void)?
    let onUebernehmen: (KFZBriefDaten) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var briefNummer: String
    @State private var marke: String
    @State private var d1Typ: String
    @State private var modell: String
    @State private var hsn: String
    @State private var tsn: String
    @State private var karosserieform: String
    @State private var baujahr: String
    @State private var fahrgestellnummer: String
    @State private var farbe: String
    @State private var hubraumCCM: String
    @State private var kraftstoff: String
    @State private var leistungPS: String
    @State private var briefNummerAktiv: Bool
    @State private var markeAktiv: Bool
    @State private var d1TypAktiv: Bool
    @State private var modellAktiv: Bool
    @State private var hsnAktiv: Bool
    @State private var tsnAktiv: Bool
    @State private var karosserieformAktiv: Bool
    @State private var baujahrAktiv: Bool
    @State private var finAktiv: Bool
    @State private var farbeAktiv: Bool
    @State private var hubraumAktiv: Bool
    @State private var kraftstoffAktiv: Bool
    @State private var leistungAktiv: Bool

    init(erkannte: KFZBriefDaten, onNeuAusschnitt: (() -> Void)? = nil, onUebernehmen: @escaping (KFZBriefDaten) -> Void) {
        self.erkannte = erkannte
        self.onNeuAusschnitt = onNeuAusschnitt
        self.onUebernehmen = onUebernehmen
        _briefNummer = State(initialValue: erkannte.briefNummer)
        _marke = State(initialValue: erkannte.marke)
        _d1Typ = State(initialValue: erkannte.d1Typ)
        _modell = State(initialValue: erkannte.modell)
        _hsn = State(initialValue: erkannte.hsn)
        _tsn = State(initialValue: Self.normalisiereTSNUI(erkannte.tsn))
        _karosserieform = State(initialValue: erkannte.karosserieform)
        _baujahr = State(initialValue: erkannte.baujahr)
        _fahrgestellnummer = State(initialValue: erkannte.fahrgestellnummer)
        _farbe = State(initialValue: erkannte.farbe)
        _hubraumCCM = State(initialValue: erkannte.hubraumCCM)
        _kraftstoff = State(initialValue: erkannte.kraftstoff)
        _leistungPS = State(initialValue: erkannte.leistungPS)
        _briefNummerAktiv = State(initialValue: !erkannte.briefNummer.isEmpty)
        _markeAktiv = State(initialValue: !erkannte.marke.isEmpty)
        _d1TypAktiv = State(initialValue: !erkannte.d1Typ.isEmpty)
        _modellAktiv = State(initialValue: !erkannte.modell.isEmpty)
        _hsnAktiv = State(initialValue: !erkannte.hsn.isEmpty)
        _tsnAktiv = State(initialValue: !erkannte.tsn.isEmpty)
        _karosserieformAktiv = State(initialValue: !erkannte.karosserieform.isEmpty)
        _baujahrAktiv = State(initialValue: !erkannte.baujahr.isEmpty)
        _finAktiv = State(initialValue: !erkannte.fahrgestellnummer.isEmpty)
        _farbeAktiv = State(initialValue: !erkannte.farbe.isEmpty)
        _hubraumAktiv = State(initialValue: !erkannte.hubraumCCM.isEmpty)
        _kraftstoffAktiv = State(initialValue: !erkannte.kraftstoff.isEmpty)
        _leistungAktiv = State(initialValue: !erkannte.leistungPS.isEmpty)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Die folgenden Daten wurden aus dem KFZ-Brief erkannt. Falls weniger als 10 Felder erkannt wurden, erfolgte eine automatische Verbesserung. Haken setzen oder entfernen, ggf. korrigieren, dann auf \"Übernehmen\" tippen.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }

                if onNeuAusschnitt != nil {
                    Section {
                        Button {
                            onNeuAusschnitt?()
                            dismiss()
                        } label: {
                            Label("Ausschnitt neu verschieben", systemImage: "arrow.uturn.backward.circle")
                                .font(.body.weight(.semibold))
                        }
                    }
                }

                Section("Erkannte Fahrzeugdaten") {
                    HStack {
                        Text("Erkannte Felder:")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("\(erkannte.feldAnzahl)/13")
                            .font(.headline)
                            .foregroundColor(erkannte.feldAnzahl >= 10 ? .green : .orange)
                    }
                    .padding(.bottom, 4)
                    
                    if !briefNummer.isEmpty { ocrZeile(titel: "Brief-Nummer", wert: $briefNummer, aktiv: $briefNummerAktiv) }
                    if !marke.isEmpty { ocrZeile(titel: "Marke (D.1)", wert: $marke, aktiv: $markeAktiv) }
                    if !d1Typ.isEmpty { ocrZeile(titel: "Typ (D.1a)", wert: $d1Typ, aktiv: $d1TypAktiv) }
                    if !modell.isEmpty { ocrZeile(titel: "Handelsbezeichnung (D.3)", wert: $modell, aktiv: $modellAktiv) }
                    if !hsn.isEmpty { ocrZeile(titel: "HSN (2.1)", wert: $hsn, aktiv: $hsnAktiv) }
                    if !tsn.isEmpty { ocrZeile(titel: "TSN (2.2)", wert: $tsn, aktiv: $tsnAktiv) }
                    if !karosserieform.isEmpty { ocrZeile(titel: "Karosserieform (Zu 5)", wert: $karosserieform, aktiv: $karosserieformAktiv) }
                    if !baujahr.isEmpty { ocrZeile(titel: "Baujahr (Erstzulassung)", wert: $baujahr, aktiv: $baujahrAktiv) }
                    if !fahrgestellnummer.isEmpty { ocrZeile(titel: "Fahrgestellnummer (FIN)", wert: $fahrgestellnummer, aktiv: $finAktiv) }
                    if !farbe.isEmpty { ocrZeile(titel: "Farbe (R)", wert: $farbe, aktiv: $farbeAktiv) }
                    if !hubraumCCM.isEmpty { ocrZeile(titel: "Hubraum (P.1 ccm)", wert: $hubraumCCM, aktiv: $hubraumAktiv) }
                    if !kraftstoff.isEmpty { ocrZeile(titel: "Kraftstoff (P.3)", wert: $kraftstoff, aktiv: $kraftstoffAktiv) }
                    if !leistungPS.isEmpty { ocrZeile(titel: "Leistung (P.2)", wert: $leistungPS, aktiv: $leistungAktiv) }
                }

                if !erkannte.hatDaten {
                    Section {
                        Label("Keine verwertbaren Daten erkannt. Bitte erneut scannen oder Daten manuell eingeben.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.subheadline)
                    }
                }
            }
            .navigationTitle("KFZ-Brief Ergebnis")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Übernehmen") {
                        var uebernommen = KFZBriefDaten()
                        if briefNummerAktiv { uebernommen.briefNummer = briefNummer.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if markeAktiv { uebernommen.marke = marke.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if d1TypAktiv { uebernommen.d1Typ = d1Typ.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if modellAktiv { uebernommen.modell = modell.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if hsnAktiv { uebernommen.hsn = hsn.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if tsnAktiv { uebernommen.tsn = Self.normalisiereTSNUI(tsn) }
                        if karosserieformAktiv { uebernommen.karosserieform = karosserieform.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if baujahrAktiv { uebernommen.baujahr = baujahr.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if finAktiv { uebernommen.fahrgestellnummer = fahrgestellnummer.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if farbeAktiv { uebernommen.farbe = farbe.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if hubraumAktiv { uebernommen.hubraumCCM = hubraumCCM.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if kraftstoffAktiv { uebernommen.kraftstoff = kraftstoff.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if leistungAktiv { uebernommen.leistungPS = leistungPS.trimmingCharacters(in: .whitespacesAndNewlines) }
                        onUebernehmen(uebernommen)
                        dismiss()
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen") { dismiss() }
                }
            }
            .onChange(of: tsn) { _, neu in
                let normalisiert = Self.normalisiereTSNUI(neu)
                if normalisiert != neu {
                    tsn = normalisiert
                }
            }
        }
    }

    private static func normalisiereTSNUI(_ text: String) -> String {
        let bereinigt = text.uppercased().replacingOccurrences(of: #"[^A-Z0-9]"#, with: "", options: .regularExpression)
        return String(bereinigt.prefix(3))
    }

    @ViewBuilder
    private func ocrZeile(titel: String, wert: Binding<String>, aktiv: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Toggle("", isOn: aktiv)
                .labelsHidden()
                .tint(AppTheme.primaryBlue)
            VStack(alignment: .leading, spacing: 4) {
                Text(titel)
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField(titel, text: wert)
                    .font(.body)
            }
        }
        .opacity(aktiv.wrappedValue ? 1.0 : 0.4)
    }
}

#Preview {
    ContentView()
    .modelContainer(for: [Fahrzeug.self, FahrzeugBild.self, FahrzeugDokument.self, Warenbewegung.self, EinkaufsEintrag.self, AppEinstellung.self, AppBenutzer.self], inMemory: true)
}

extension ModelContainer {
    static var testContainer: ModelContainer {
        let schema = Schema([Fahrzeug.self, FahrzeugBild.self, FahrzeugDokument.self, Warenbewegung.self, EinkaufsEintrag.self, AppEinstellung.self, AppBenutzer.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let ctx = container.mainContext

        let testFahrzeuge: [(String, String, Int, String, String, String, Int, String, String, String, Double, Double?, Bool, Bool, String)] = [
            ("BMW", "M4", 2016, "WBS3R91090K800198", "Orange", "Benzin", 69000, "2.Hand", "4fach", "07/2025", 46000, 51800, true, true, "Sportwagen/Coupe"),
            ("BMW", "i3 S 120AH", 2019, "WBY8P610607E27899", "Schwarz", "Elektro", 49000, "2.Hand", "8fach", "07/2026", 26500, nil, false, false, "Kleinwagen"),
            ("VW", "T6 California Beach 4Motion", 2019, "WV2ZZZ7HZKH091758", "Rot", "Diesel", 57000, "1.Hand", "4fach", "05/2026", 56000, nil, false, false, "Van/Kleinbus"),
        ]

        for eintrag in testFahrzeuge {
            let fahrzeug = Fahrzeug(
                marke: eintrag.0,
                modell: eintrag.1,
                baujahr: eintrag.2,
                fahrgestellnummer: eintrag.3,
                standort: "Ausstellflaeche",
                einkaufspreis: eintrag.10,
                verkaufspreis: eintrag.11,
                verkauft: eintrag.12,
                farbe: eintrag.4,
                kraftstoff: eintrag.5,
                kilometerstand: eintrag.6,
                vorbesitzer: eintrag.7,
                bereifung: eintrag.8,
                tuev: eintrag.9,
                fahrzeugKategorie: eintrag.14,
                karosserieform: eintrag.14,
                getriebe: "Automatik",
                leistungPS: 200,
                ausstattungsmerkmale: "Navigationssystem, Sitzheizung",
                istArchiviert: eintrag.13,
                archiviertAm: eintrag.13 ? .now : nil,
                archivGrund: eintrag.13 ? "Preview-Archiv" : ""
            )
            ctx.insert(fahrzeug)
        }

        return container
    }
}

#Preview("Mit Testdaten") {
    ContentView()
        .modelContainer(.testContainer)
}

//
//  Item.swift
//  Auto Assistenz 2.0
//
//  Created by Thomas Becker on 09.04.26.
//

import Foundation
import SwiftData

@Model
final class Fahrzeug {
    var erstelltAm: Date = Date.now
    var fahrzeugNummer: Int = 0
    var briefNummer: String = ""
    var marke: String = ""
    var d1Typ: String = ""
    var modell: String = ""
    var hsn: String = ""
    var tsn: String = ""
    var baujahr: Int = 0
    var fahrgestellnummer: String = ""
    var hubraumCCM: String = ""
    var standort: String
    var einkaufspreis: Double
    var verkaufspreis: Double?
    var verkauft: Bool
    var verkaufsdatum: Date?
    // Erweiterte Felder
    var farbe: String
    var kraftstoff: String       // Benzin / Diesel / Elektro / Hybrid / Erdgas
    var kilometerstand: Int
    var vorbesitzer: String      // 1.Hand / 2.Hand etc.
    var bereifung: String        // 4fach / 8fach
    var tuev: String             // z. B. "07/2025" oder "neu"
    var notiz: String
    var fahrzeugKategorie: String
    var karosserieform: String
    var getriebe: String
    var leistungPS: Int
    var ausstattungsmerkmale: String
    var unfallStatus: String?
    var istReserviert: Bool
    var reserviertAm: Date?
    var reservierungAnrede: String
    var reservierungVorname: String
    var reservierungNachname: String
    var reservierungStrasse: String
    var reservierungPlz: String
    var reservierungOrt: String
    var reservierungTelefon: String
    var reservierungEmail: String
    var reservierungGeburtsdatum: Date?
    var reservierungAusweisnummer: String
    var reservierungKaufpreis: Double?
    var reservierungNotiz: String
    var istArchiviert: Bool
    var archiviertAm: Date?
    var archivGrund: String
    @Relationship(deleteRule: .cascade, inverse: \FahrzeugBild.fahrzeug) var bilder: [FahrzeugBild]
    @Relationship(deleteRule: .cascade, inverse: \FahrzeugDokument.fahrzeug) var dokumente: [FahrzeugDokument]

    init(
        erstelltAm: Date = Date.now,
        fahrzeugNummer: Int = 0,
        briefNummer: String = "",
        marke: String,
        d1Typ: String = "",
        modell: String,
        hsn: String = "",
        tsn: String = "",
        baujahr: Int,
        fahrgestellnummer: String,
        hubraumCCM: String = "",
        standort: String,
        einkaufspreis: Double,
        verkaufspreis: Double? = nil,
        verkauft: Bool = false,
        verkaufsdatum: Date? = nil,
        farbe: String = "",
        kraftstoff: String = "",
        kilometerstand: Int = 0,
        vorbesitzer: String = "",
        bereifung: String = "",
        tuev: String = "",
        notiz: String = "",
        fahrzeugKategorie: String = "",
        karosserieform: String = "",
        getriebe: String = "",
        leistungPS: Int = 0,
        ausstattungsmerkmale: String = "",
        unfallStatus: String? = nil,
        istReserviert: Bool = false,
        reserviertAm: Date? = nil,
        reservierungAnrede: String = "",
        reservierungVorname: String = "",
        reservierungNachname: String = "",
        reservierungStrasse: String = "",
        reservierungPlz: String = "",
        reservierungOrt: String = "",
        reservierungTelefon: String = "",
        reservierungEmail: String = "",
        reservierungGeburtsdatum: Date? = nil,
        reservierungAusweisnummer: String = "",
        reservierungKaufpreis: Double? = nil,
        reservierungNotiz: String = "",
        istArchiviert: Bool = false,
        archiviertAm: Date? = nil,
        archivGrund: String = "",
        bilder: [FahrzeugBild] = [],
        dokumente: [FahrzeugDokument] = []
    ) {
        self.erstelltAm = erstelltAm
        self.fahrzeugNummer = fahrzeugNummer
        self.briefNummer = briefNummer
        self.marke = marke
        self.d1Typ = d1Typ
        self.modell = modell
        self.hsn = hsn
        self.tsn = tsn
        self.baujahr = baujahr
        self.fahrgestellnummer = fahrgestellnummer
        self.hubraumCCM = hubraumCCM
        self.standort = standort
        self.einkaufspreis = einkaufspreis
        self.verkaufspreis = verkaufspreis
        self.verkauft = verkauft
        self.verkaufsdatum = verkaufsdatum
        self.farbe = farbe
        self.kraftstoff = kraftstoff
        self.kilometerstand = kilometerstand
        self.vorbesitzer = vorbesitzer
        self.bereifung = bereifung
        self.tuev = tuev
        self.notiz = notiz
        self.fahrzeugKategorie = fahrzeugKategorie
        self.karosserieform = karosserieform
        self.getriebe = getriebe
        self.leistungPS = leistungPS
        self.ausstattungsmerkmale = ausstattungsmerkmale
        self.unfallStatus = unfallStatus
        self.istReserviert = istReserviert
        self.reserviertAm = reserviertAm
        self.reservierungAnrede = reservierungAnrede
        self.reservierungVorname = reservierungVorname
        self.reservierungNachname = reservierungNachname
        self.reservierungStrasse = reservierungStrasse
        self.reservierungPlz = reservierungPlz
        self.reservierungOrt = reservierungOrt
        self.reservierungTelefon = reservierungTelefon
        self.reservierungEmail = reservierungEmail
        self.reservierungGeburtsdatum = reservierungGeburtsdatum
        self.reservierungAusweisnummer = reservierungAusweisnummer
        self.reservierungKaufpreis = reservierungKaufpreis
        self.reservierungNotiz = reservierungNotiz
        self.istArchiviert = istArchiviert
        self.archiviertAm = archiviertAm
        self.archivGrund = archivGrund
        self.bilder = bilder
        self.dokumente = dokumente
    }
}

@Model
final class FahrzeugBild {
    var erstelltAm: Date
    var reihenfolge: Int
    @Attribute(.externalStorage) var bildData: Data
    var fahrzeug: Fahrzeug?

    init(erstelltAm: Date = .now, reihenfolge: Int, bildData: Data, fahrzeug: Fahrzeug? = nil) {
        self.erstelltAm = erstelltAm
        self.reihenfolge = reihenfolge
        self.bildData = bildData
        self.fahrzeug = fahrzeug
    }
}

@Model
final class FahrzeugDokument {
    var erstelltAm: Date
    var reihenfolge: Int
    var typ: String
    var dateiname: String
    @Attribute(.externalStorage) var dokumentData: Data
    var fahrzeug: Fahrzeug?

    init(
        erstelltAm: Date = .now,
        reihenfolge: Int,
        typ: String = "Scan",
        dateiname: String,
        dokumentData: Data,
        fahrzeug: Fahrzeug? = nil
    ) {
        self.erstelltAm = erstelltAm
        self.reihenfolge = reihenfolge
        self.typ = typ
        self.dateiname = dateiname
        self.dokumentData = dokumentData
        self.fahrzeug = fahrzeug
    }
}

@Model
final class Warenbewegung {
    var datum: Date
    var typ: String
    var fahrzeugName: String
    var fahrgestellnummer: String
    var notiz: String

    init(
        datum: Date = .now,
        typ: String,
        fahrzeugName: String,
        fahrgestellnummer: String,
        notiz: String = ""
    ) {
        self.datum = datum
        self.typ = typ
        self.fahrzeugName = fahrzeugName
        self.fahrgestellnummer = fahrgestellnummer
        self.notiz = notiz
    }
}

@Model
final class EinkaufsEintrag {
    var titel: String
    var menge: Int
    var erledigt: Bool
    var erstelltAm: Date

    init(titel: String, menge: Int = 1, erledigt: Bool = false, erstelltAm: Date = .now) {
        self.titel = titel
        self.menge = max(1, menge)
        self.erledigt = erledigt
        self.erstelltAm = erstelltAm
    }
}

@Model
final class AppEinstellung {
    var haendlerName: String
    var standardStandort: String
    var autohausRechtsform: String
    var autohausLeitung: String
    var autohausStrasse: String
    var autohausPlz: String
    var autohausOrt: String
    var autohausLand: String
    var autohausTelefon: String
    var autohausMobil: String
    var autohausFax: String
    var autohausEmail: String
    var autohausWebsite: String
    var autohausSteuernummer: String
    var autohausUstId: String
    var autohausHandelsregister: String
    var autohausRegistergericht: String
    var autohausBankname: String
    var autohausIban: String
    var autohausBic: String
    @Attribute(.externalStorage) var autohausLogoData: Data?
    var fahrzeugEingabeAbschnittReihenfolgeCSV: String
    var hinweiseAktiv: Bool
    var standardSortierung: String
    var darstellung: String
    var adminPin: String
    var adminModusAktiv: Bool
    var standardKategorie: String
    var standardKarosserieform: String
    var standardGetriebe: String
    var benutzerRolle: String        // "chef" oder "verkaeufer"
    var adminEmail: String
    var istErststartAbgeschlossen: Bool
    var zugangsmodusFestgelegt: Bool
    var istAdminGeraet: Bool                 // true = Admin-Ersteinrichtungsgeraet, false = Mitarbeiter-Geraet
    var cloudFreigegebenAufDiesemGeraet: Bool
    var geraetFreigeschaltet: Bool
    var benutzerEmailLokal: String
    var vorAdminBenutzerEmail: String
    var vorAdminBenutzerRolle: String
    var offenerFreigabeCode: String
    var offenerFreigabeEmail: String
    var offenerFreigabeRolle: String
    var letzteSyncAm: Date?
    var autoSyncAktiv: Bool

    init(
        haendlerName: String = "Mein Autohaus",
        standardStandort: String = "Hauptplatz",
        autohausRechtsform: String = "GmbH",
        autohausLeitung: String = "",
        autohausStrasse: String = "",
        autohausPlz: String = "",
        autohausOrt: String = "",
        autohausLand: String = "Deutschland",
        autohausTelefon: String = "",
        autohausMobil: String = "",
        autohausFax: String = "",
        autohausEmail: String = "",
        autohausWebsite: String = "",
        autohausSteuernummer: String = "",
        autohausUstId: String = "",
        autohausHandelsregister: String = "",
        autohausRegistergericht: String = "",
        autohausBankname: String = "",
        autohausIban: String = "",
        autohausBic: String = "",
        autohausLogoData: Data? = nil,
        fahrzeugEingabeAbschnittReihenfolgeCSV: String = "",
        hinweiseAktiv: Bool = true,
        standardSortierung: String = "neueste-zuerst",
        darstellung: String = "system",
        adminPin: String = "",
        adminModusAktiv: Bool = false,
        standardKategorie: String = "Gebrauchtwagen",
        standardKarosserieform: String = "SUV/Gelaendewagen/Pickup",
        standardGetriebe: String = "Automatik",
        benutzerRolle: String = "chef",
        adminEmail: String = "",
        istErststartAbgeschlossen: Bool = false,
        zugangsmodusFestgelegt: Bool = false,
        istAdminGeraet: Bool = false,
        cloudFreigegebenAufDiesemGeraet: Bool = false,
        geraetFreigeschaltet: Bool = false,
        benutzerEmailLokal: String = "",
        vorAdminBenutzerEmail: String = "",
        vorAdminBenutzerRolle: String = "",
        offenerFreigabeCode: String = "",
        offenerFreigabeEmail: String = "",
        offenerFreigabeRolle: String = "",
        letzteSyncAm: Date? = nil,
        autoSyncAktiv: Bool = true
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
        self.zugangsmodusFestgelegt = zugangsmodusFestgelegt
        self.istAdminGeraet = istAdminGeraet
        self.cloudFreigegebenAufDiesemGeraet = cloudFreigegebenAufDiesemGeraet
        self.geraetFreigeschaltet = geraetFreigeschaltet
        self.benutzerEmailLokal = benutzerEmailLokal
        self.vorAdminBenutzerEmail = vorAdminBenutzerEmail
        self.vorAdminBenutzerRolle = vorAdminBenutzerRolle
        self.offenerFreigabeCode = offenerFreigabeCode
        self.offenerFreigabeEmail = offenerFreigabeEmail
        self.offenerFreigabeRolle = offenerFreigabeRolle
        self.letzteSyncAm = letzteSyncAm
        self.autoSyncAktiv = autoSyncAktiv
    }
}

@Model
final class AppBenutzer {
    var email: String
    var rolle: String
    var freigabeCode: String
    var erlaubteBereicheCSV: String
    var gewuenschteBereicheCSV: String
    var cloudSynchronisiert: Bool
    var istAktiv: Bool
    var erstelltAm: Date
    var zuletztFreigeschaltetAm: Date?

    init(
        email: String,
        rolle: String = "verkaeufer",
        freigabeCode: String = "",
        erlaubteBereicheCSV: String = "",
        gewuenschteBereicheCSV: String = "",
        cloudSynchronisiert: Bool = false,
        istAktiv: Bool = true,
        erstelltAm: Date = .now,
        zuletztFreigeschaltetAm: Date? = nil
    ) {
        self.email = email
        self.rolle = rolle
        self.freigabeCode = freigabeCode
        self.erlaubteBereicheCSV = erlaubteBereicheCSV
        self.gewuenschteBereicheCSV = gewuenschteBereicheCSV
        self.cloudSynchronisiert = cloudSynchronisiert
        self.istAktiv = istAktiv
        self.erstelltAm = erstelltAm
        self.zuletztFreigeschaltetAm = zuletztFreigeschaltetAm
    }
}

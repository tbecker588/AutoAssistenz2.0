//
//  Auto_Assistenz_2_0App.swift
//  Auto Assistenz 2.0
//
//  Created by Thomas Becker on 09.04.26.
//

import SwiftUI
import SwiftData
import UIKit

@main
struct Auto_Assistenz_2_0App: App {
    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            Fahrzeug.self,
            FahrzeugBild.self,
            FahrzeugDokument.self,
            Warenbewegung.self,
            EinkaufsEintrag.self,
            AppEinstellung.self,
            AppBenutzer.self,
        ])
        let storeName = "Auto_Assistenz_2_0"
        let appSupportURL = URL.applicationSupportDirectory
        let modelConfiguration = ModelConfiguration(
            storeName,
            schema: schema,
            isStoredInMemoryOnly: false
        )

        try? FileManager.default.createDirectory(
            at: appSupportURL,
            withIntermediateDirectories: true
        )

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            // Falls ein altes, nicht migrierbares Schema lokal liegt, den Store einmalig neu aufsetzen.
            let storeBasenamen = ["\(storeName).store", "\(storeName).sqlite"]
            let nebenDateien = storeBasenamen.flatMap { basis in
                [
                    appSupportURL.appending(path: basis),
                    appSupportURL.appending(path: basis + "-wal"),
                    appSupportURL.appending(path: basis + "-shm"),
                ]
            }

            let defaultKandidaten = [
                appSupportURL.appending(path: "default.store"),
                appSupportURL.appending(path: "default.store-wal"),
                appSupportURL.appending(path: "default.store-shm"),
            ]

            for url in nebenDateien + defaultKandidaten {
                try? FileManager.default.removeItem(at: url)
            }

            do {
                return try ModelContainer(for: schema, configurations: [modelConfiguration])
            } catch {
                fatalError("Could not create ModelContainer after reset: \(error)")
            }
        }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onAppear {
                    vergebeFahrzeugnummernWennNoetig(in: sharedModelContainer.mainContext)
                    legeTestdatenAnWennLeer(in: sharedModelContainer.mainContext)
                    vergebeFahrzeugnummernWennNoetig(in: sharedModelContainer.mainContext)
                    ergaenzeBeispielbilderWennFehlen(in: sharedModelContainer.mainContext)
                }
        }
        .modelContainer(sharedModelContainer)
    }

    private func vergebeFahrzeugnummernWennNoetig(in context: ModelContext) {
        let descriptor = FetchDescriptor<Fahrzeug>(sortBy: [SortDescriptor(\Fahrzeug.erstelltAm, order: .forward)])
        let fahrzeuge = (try? context.fetch(descriptor)) ?? []
        var bereitsBelegt = Set<Int>()

        for fahrzeug in fahrzeuge {
            let nummer = fahrzeug.fahrzeugNummer
            let nummerIstGueltig = (1 ... 99).contains(nummer)
            let nummerDarfFreigegebenSein = fahrzeug.verkauft && fahrzeug.istArchiviert

            if nummerDarfFreigegebenSein {
                if !nummerIstGueltig {
                    fahrzeug.fahrzeugNummer = freieNummer(aus: bereitsBelegt) ?? 0
                }
                continue
            }

            if nummerIstGueltig && !bereitsBelegt.contains(nummer) {
                bereitsBelegt.insert(nummer)
            } else if let neueNummer = freieNummer(aus: bereitsBelegt) {
                fahrzeug.fahrzeugNummer = neueNummer
                bereitsBelegt.insert(neueNummer)
            } else {
                fahrzeug.fahrzeugNummer = 0
            }
        }
    }

    private func freieNummer(aus belegtenNummern: Set<Int>) -> Int? {
        (1 ... 99).first { !belegtenNummern.contains($0) }
    }

    private func legeTestdatenAnWennLeer(in context: ModelContext) {
        let vorhandene = (try? context.fetch(FetchDescriptor<Fahrzeug>())) ?? []
        guard vorhandene.isEmpty else { return }

        struct TestFzg {
            let marke, modell, fin, farbe, kraftstoff, vorbesitzer, bereifung, tuev: String
            let kategorie, karosserieform, getriebe, ausstattung, archivGrund: String
            let baujahr, km: Int
            let ps: Int
            let ek: Double
            let vk: Double?
            let verkauft: Bool
            let archiviert: Bool
        }

        let daten: [TestFzg] = [
            TestFzg(marke: "BMW", modell: "M4", fin: "WBS3R91090K800198",
                    farbe: "Orange", kraftstoff: "Benzin", vorbesitzer: "2.Hand",
                    bereifung: "4fach", tuev: "07/2025",
                    kategorie: "Sportwagen/Coupe", karosserieform: "Coupe", getriebe: "Automatik", ausstattung: "LED-Scheinwerfer, Navigationssystem, Sitzheizung, Head-up-Display", archivGrund: "Bereits verkauft und dokumentiert",
                    baujahr: 2016, km: 69000, ps: 431, ek: 46000, vk: 51800, verkauft: true, archiviert: true),
            TestFzg(marke: "BMW", modell: "X4 2.0d xDrive Aut.", fin: "WBAXX110300F80391",
                    farbe: "Schwarz", kraftstoff: "Diesel", vorbesitzer: "1.Hand",
                    bereifung: "8fach", tuev: "05/2026",
                    kategorie: "SUV/Gelaendewagen/Pickup", karosserieform: "SUV/Gelaendewagen/Pickup", getriebe: "Automatik", ausstattung: "Allrad, Leder, Navigationssystem, Rueckfahrkamera", archivGrund: "Verkauft und ins Archiv verschoben",
                    baujahr: 2015, km: 106000, ps: 190, ek: 23000, vk: 25800, verkauft: true, archiviert: true),
            TestFzg(marke: "Mercedes Benz", modell: "CLA35 AMG", fin: "WDD1186511N025421",
                    farbe: "Schwarz", kraftstoff: "Benzin", vorbesitzer: "1.Hand",
                    bereifung: "4fach", tuev: "12/2024",
                    kategorie: "Limousine", karosserieform: "Limousine", getriebe: "Automatik", ausstattung: "AMG-Line, Panorama-Dach, LED-Scheinwerfer", archivGrund: "Vorführwagenhistorie abgeschlossen",
                    baujahr: 2019, km: 49000, ps: 306, ek: 45000, vk: 45999, verkauft: true, archiviert: true),
            TestFzg(marke: "BMW", modell: "i3 S 120AH", fin: "WBY8P610607E27899",
                    farbe: "Schwarz", kraftstoff: "Elektro", vorbesitzer: "2.Hand",
                    bereifung: "8fach", tuev: "07/2026",
                    kategorie: "Kleinwagen", karosserieform: "Kleinwagen", getriebe: "Automatik", ausstattung: "Sitzheizung, Navigationssystem, Klimaautomatik", archivGrund: "",
                    baujahr: 2019, km: 49000, ps: 184, ek: 26500, vk: nil, verkauft: false, archiviert: false),
            TestFzg(marke: "Mercedes Benz", modell: "GLS350", fin: "WDC1688241A823651",
                    farbe: "Silber", kraftstoff: "Diesel", vorbesitzer: "3.Hand",
                    bereifung: "4fach", tuev: "01/2025",
                    kategorie: "SUV/Gelaendewagen/Pickup", karosserieform: "SUV/Gelaendewagen/Pickup", getriebe: "Automatik", ausstattung: "7-Sitzer, Luftfederung, Navi, Rueckfahrkamera", archivGrund: "Verkauft und abgeschlossen",
                    baujahr: 2016, km: 124000, ps: 258, ek: 43500, vk: 47800, verkauft: true, archiviert: false),
            TestFzg(marke: "Porsche", modell: "Cabrio 991", fin: "WP0ZZZ99ZES170128",
                    farbe: "Schwarz", kraftstoff: "Benzin", vorbesitzer: "3.Hand",
                    bereifung: "4fach", tuev: "neu",
                    kategorie: "Cabrio/Roadster", karosserieform: "Cabrio/Roadster", getriebe: "Automatik", ausstattung: "BOSE, Sport Chrono, Leder, PCM Navigation", archivGrund: "Sammlerfahrzeug verkauft",
                    baujahr: 2014, km: 64000, ps: 400, ek: 117000, vk: 125000, verkauft: true, archiviert: true),
            TestFzg(marke: "BMW", modell: "530i xDrive M Sport", fin: "WBAJA71040WB99575",
                    farbe: "Weiß", kraftstoff: "Benzin", vorbesitzer: "2.Hand",
                    bereifung: "4fach", tuev: "neu",
                    kategorie: "Kombi", karosserieform: "Kombi", getriebe: "Automatik", ausstattung: "M Sportpaket, HUD, Assistenzpaket, Leder", archivGrund: "",
                    baujahr: 2017, km: 88000, ps: 252, ek: 30500, vk: nil, verkauft: false, archiviert: false),
            TestFzg(marke: "Volvo", modell: "XC60", fin: "YV1DZA5C6G2920825",
                    farbe: "Grau", kraftstoff: "Diesel", vorbesitzer: "2.Hand",
                    bereifung: "4fach", tuev: "10/2025",
                    kategorie: "SUV/Gelaendewagen/Pickup", karosserieform: "SUV/Gelaendewagen/Pickup", getriebe: "Automatik", ausstattung: "Leder, Navi, LED, Abstandstempomat", archivGrund: "",
                    baujahr: 2016, km: 28000, ps: 190, ek: 25000, vk: 28800, verkauft: true, archiviert: false),
            TestFzg(marke: "Mini", modell: "Cooper 1.5", fin: "WMWXR31080TP38435",
                    farbe: "Blau", kraftstoff: "Benzin", vorbesitzer: "1.Hand",
                    bereifung: "4fach", tuev: "09/2025",
                    kategorie: "Kleinwagen", karosserieform: "Kleinwagen", getriebe: "Schaltgetriebe", ausstattung: "Klimaautomatik, Sitzheizung, Tempomat", archivGrund: "",
                    baujahr: 2018, km: 44000, ps: 136, ek: 14300, vk: 16700, verkauft: true, archiviert: false),
            TestFzg(marke: "VW", modell: "T6 California Beach 4Motion", fin: "WV2ZZZ7HZKH091758",
                    farbe: "Rot", kraftstoff: "Diesel", vorbesitzer: "1.Hand",
                    bereifung: "4fach", tuev: "05/2026",
                    kategorie: "Van/Kleinbus", karosserieform: "Van/Kleinbus", getriebe: "Automatik", ausstattung: "Standheizung, Navi, Allrad, Markise", archivGrund: "",
                    baujahr: 2019, km: 57000, ps: 199, ek: 56000, vk: nil, verkauft: false, archiviert: false),
        ]

        for (i, t) in daten.enumerated() {
            let einDatum = Calendar.current.date(
                byAdding: .day, value: -(i * 18 + 10), to: .now
            ) ?? .now
            let fzg = Fahrzeug(
                erstelltAm: einDatum,
                fahrzeugNummer: i + 1,
                marke: t.marke,
                modell: t.modell,
                baujahr: t.baujahr,
                fahrgestellnummer: t.fin,
                standort: "Ausstellfläche",
                einkaufspreis: t.ek,
                verkaufspreis: t.vk,
                verkauft: t.verkauft,
                verkaufsdatum: t.verkauft ? einDatum.addingTimeInterval(Double(i * 7 + 5) * 86400) : nil,
                farbe: t.farbe,
                kraftstoff: t.kraftstoff,
                kilometerstand: t.km,
                vorbesitzer: t.vorbesitzer,
                bereifung: t.bereifung,
                tuev: t.tuev,
                fahrzeugKategorie: t.kategorie,
                karosserieform: t.karosserieform,
                getriebe: t.getriebe,
                leistungPS: t.ps,
                ausstattungsmerkmale: t.ausstattung,
                istArchiviert: t.archiviert,
                archiviertAm: t.archiviert ? einDatum.addingTimeInterval(Double(i * 9 + 3) * 86400) : nil,
                archivGrund: t.archivGrund
            )
            context.insert(fzg)
            fuegeBeispielbilder(zu: fzg, index: i, in: context)
        }
    }

    private func ergaenzeBeispielbilderWennFehlen(in context: ModelContext) {
        let fahrzeuge = (try? context.fetch(FetchDescriptor<Fahrzeug>())) ?? []

        for (index, fahrzeug) in fahrzeuge.enumerated() where fahrzeug.bilder.isEmpty {
            fuegeBeispielbilder(zu: fahrzeug, index: index, in: context)
        }
    }

    private func fuegeBeispielbilder(zu fahrzeug: Fahrzeug, index: Int, in context: ModelContext) {
        let farben: [UIColor] = [
            .systemBlue, .systemRed, .systemGreen, .systemOrange,
            .systemIndigo, .systemTeal, .systemPink, .systemBrown,
        ]

        let bildVarianten = [
            (titel: fahrzeug.marke, untertitel: fahrzeug.modell, symbol: "car.fill"),
            (titel: fahrzeug.farbe.isEmpty ? "Auto Assistenz" : fahrzeug.farbe, untertitel: fahrzeug.fahrgestellnummer, symbol: "steeringwheel")
        ]

        for (bildIndex, variante) in bildVarianten.enumerated() {
            guard let data = generiereBeispielbild(
                titel: variante.titel,
                untertitel: variante.untertitel,
                symbol: variante.symbol,
                farbe: farben[(index + bildIndex) % farben.count]
            ) else {
                continue
            }

            let bild = FahrzeugBild(reihenfolge: bildIndex, bildData: data, fahrzeug: fahrzeug)
            fahrzeug.bilder.append(bild)
            context.insert(bild)
        }
    }

    private func generiereBeispielbild(titel: String, untertitel: String, symbol: String, farbe: UIColor) -> Data? {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800))

        let image = renderer.image { context in
            let colors = [farbe.cgColor, farbe.withAlphaComponent(0.55).cgColor]
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1])
            context.cgContext.drawLinearGradient(
                gradient!,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: 1200, y: 800),
                options: []
            )

            UIColor.white.withAlphaComponent(0.18).setFill()
            UIBezierPath(roundedRect: CGRect(x: 48, y: 48, width: 1104, height: 704), cornerRadius: 38).fill()

            if let symbolImage = UIImage(systemName: symbol)?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                let symbolRect = CGRect(x: 80, y: 96, width: 150, height: 110)
                symbolImage.draw(in: symbolRect)
            }

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 64, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            let subtitleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 34, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.92),
            ]
            let footerAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 28, weight: .regular),
                .foregroundColor: UIColor.white.withAlphaComponent(0.82),
            ]

            (titel as NSString).draw(in: CGRect(x: 80, y: 260, width: 1040, height: 90), withAttributes: titleAttrs)
            (untertitel as NSString).draw(in: CGRect(x: 80, y: 350, width: 1040, height: 60), withAttributes: subtitleAttrs)
            ("Beispielfoto" as NSString).draw(in: CGRect(x: 80, y: 680, width: 1040, height: 40), withAttributes: footerAttrs)
        }

        return image.jpegData(compressionQuality: 0.88)
    }
}

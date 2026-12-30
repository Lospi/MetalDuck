//
//  DeviceCapabilityDatabaseTests.swift
//  MetalDuckTests
//
//  Verifies that bundled DeviceCapabilities.json decodes cleanly, uses valid
//  ProcessingResolution values, and resolves chip lookups without collisions.
//

import Foundation
import Testing
@testable import MetalDuck

@MainActor
struct DeviceCapabilityDatabaseTests {

    private let database = DeviceCapabilityDatabase(bundle: Bundle(for: AppCoordinator.self))

    @Test("Bundled DeviceCapabilities.json decodes all 14 chip entries cleanly", .tags(.upscaling))
    func bundledDatabaseDecodesAllEntries() {
        #expect(database.entries.count == 14)
        #expect(database.entries.allSatisfy { $0.reportCount > 0 })
    }

    @Test("Every chip pattern is unique and uses valid disjoint ProcessingResolution values", .tags(.upscaling))
    func entriesUseValidUniquePatternsAndDisjointResolutions() {
        let patterns = database.entries.map(\.chipPattern)
        #expect(Set(patterns).count == patterns.count)

        for entry in database.entries {
            let fi = entry.frameInterpolation

            for raw in fi.supported {
                #expect(ProcessingResolution(rawValue: raw) != nil, "Invalid supported resolution '\(raw)' for \(entry.chipPattern)")
            }
            for raw in fi.unsupported {
                #expect(ProcessingResolution(rawValue: raw) != nil, "Invalid unsupported resolution '\(raw)' for \(entry.chipPattern)")
            }
            if let recommended = fi.recommended {
                #expect(ProcessingResolution(rawValue: recommended) != nil, "Invalid recommended resolution '\(recommended)' for \(entry.chipPattern)")
                #expect(fi.supported.contains(recommended), "Recommended resolution '\(recommended)' must be in supported for \(entry.chipPattern)")
            }

            let overlap = Set(fi.supported).intersection(Set(fi.unsupported))
            #expect(overlap.isEmpty, "Overlapping supported/unsupported resolutions \(overlap) for \(entry.chipPattern)")
        }
    }

    @Test(
        "Each known chip resolves to its own compatibility data",
        .tags(.upscaling),
        arguments: [
            "Apple M1",
            "Apple M1 Pro",
            "Apple M1 Max",
            "Apple M2 Pro",
            "Apple M2 Max",
            "Apple M3",
            "Apple M3 Pro",
            "Apple M3 Max",
            "Apple M4",
            "Apple M4 Pro",
            "Apple M4 Max",
            "Apple M5",
            "Apple M5 Pro",
            "Apple A18 Pro"
        ]
    )
    func exactMatchResolvesToOwnEntry(chip: String) {
        let matched = database.entry(for: chip)
        #expect(matched?.chipPattern == chip)
        #expect(database.frameInterpolationSupport(for: .p360, chip: chip) == .knownSupported)
        #expect(database.frameInterpolationSupport(for: .p720, chip: chip) == .knownSupported)
        #expect(database.frameInterpolationSupport(for: .p1080, chip: chip) == .knownUnsupported)
        #expect(database.frameInterpolationSupport(for: .p1440, chip: chip) == .knownUnsupported)
        #expect(database.recommendedFrameInterpolationResolution(chip: chip) == .p720)
    }

    @Test("Whitespace and case do not change the chip variant", .tags(.upscaling))
    func normalizedChipName() {
        let database = DeviceCapabilityDatabase(
            bundle: Bundle(for: AppCoordinator.self),
            currentChip: "  APPLE  m4\tPro\n"
        )
        #expect(database.entry()?.chipPattern == "Apple M4 Pro")
    }

    @Test(
        "Partial names and unreported variants never inherit another chip's results",
        .tags(.upscaling),
        arguments: [
            "", "  ", "Apple", "Apple M", "Apple M2", "Apple M1 Ultra",
            "Apple M4 Ultra", "Apple M5 Max", "Apple M10", "Intel UHD Graphics 630"
        ]
    )
    func unknownChipReturnsNoData(unknownChip: String) {
        #expect(database.entry(for: unknownChip) == nil)
        #expect(database.frameInterpolationSupport(for: .p720, chip: unknownChip) == .noData)
        #expect(database.recommendedFrameInterpolationResolution(chip: unknownChip) == nil)
    }
}

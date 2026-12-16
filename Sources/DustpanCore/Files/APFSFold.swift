import Foundation

/// The key under which a case-insensitive APFS volume sees one name: NFD, case folding, NFD again, then
/// upper- and lower-casing (folding alone leaves apart a few letters APFS joins, e.g. U+1C80 and "В").
/// It may join more than APFS does (dotless "ı" and "I"): that only drops a candidate, the safe direction.
func apfsFolded(_ name: String) -> String {
    name.decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
        .decomposedStringWithCanonicalMapping.uppercased().lowercased()
}

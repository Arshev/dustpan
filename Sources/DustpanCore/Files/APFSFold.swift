import Foundation

/// The key under which a case-insensitive APFS volume sees one name: NFD, case folding, NFD again, then
/// upper- and lower-casing (folding alone leaves apart a few letters APFS joins, e.g. U+1C80 and "В").
/// It may join more than APFS does (dotless "ı" and "I"). Which way that errs depends on the caller: in
/// `ProjectArtifactScanner` it only drops a candidate (the safe direction), but in `LeftoverMatcher` it can ADD one —
/// an entry of another app whose name folds to this app's. That is why a name match there is guarded by
/// `otherNames`: when the name also folds to another app's, it is shown but not preselected.
func apfsFolded(_ name: String) -> String {
    name.decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
        .decomposedStringWithCanonicalMapping.uppercased().lowercased()
}

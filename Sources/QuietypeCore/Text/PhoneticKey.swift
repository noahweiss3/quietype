import Foundation

public enum PhoneticKey {
    public static func key(_ word: String) -> String {
        let letters = Array(
            String(word.lowercased().filter(\.isLetter))
                .replacingOccurrences(of: "ph", with: "f")
                .replacingOccurrences(of: "ck", with: "k")
        )
        var key = ""
        for (index, letter) in letters.enumerated() {
            let consonants: String
            switch letter {
            case "a", "e", "i", "o", "u", "h", "w", "y":
                continue
            case "c":
                let next = index + 1
                consonants = next < letters.count && "eiy".contains(letters[next]) ? "s" : "k"
            case "q":
                consonants = "k"
            case "x":
                consonants = "ks"
            case "z":
                consonants = "s"
            default:
                consonants = String(letter)
            }
            for consonant in consonants where consonant != key.last {
                key.append(consonant)
            }
        }
        return key
    }
}

import Foundation

/// The arguments for a QEMU program. Each is one item of the list, so names
/// and paths with spaces need no quoting.
public struct QEMUArguments {
    public private(set) var list: [String] = []

    /// Add an option, and its value if it takes one: add("-m", "4G")
    mutating func add(_ option: String, _ value: String? = nil) {
        list.append(option)
        if let value { list.append(value) }
    }

    mutating func addDevice(_ device: String) {
        add("-device", device)
    }

    /// Add options written as in a shell: -device "a b",x=1
    mutating func addShellWords(_ text: String) throws {
        list += try ShellWords.split(text)
    }
}

extension String {
    /// This text as a value inside a QEMU option, where a comma would start
    /// the next value: QEMU reads two commas as one.
    var asQEMUValue: String { replacingOccurrences(of: ",", with: ",,") }
}

/// Splits a line into words, and quotes words, as a shell does.
public enum ShellWords {
    public static func split(_ line: String) throws -> [String] {
        var words: [String] = []
        var word = ""
        var isInWord = false
        var openQuote: Character?
        var isEscaped = false

        for character in line {
            if isEscaped {
                // In double quotes a backslash only counts before these
                if openQuote == "\"" && character != "\"" && character != "\\" { word.append("\\") }
                word.append(character)
                isEscaped = false
            } else if character == "\\" && openQuote != "'" {
                isEscaped = true
                isInWord = true
            } else if let quote = openQuote {
                if character == quote { openQuote = nil } else { word.append(character) }
            } else if character == "'" || character == "\"" {
                openQuote = character
                isInWord = true         // so that "" is a word too
            } else if character.isWhitespace {
                if isInWord { words.append(word) }
                word = ""
                isInWord = false
            } else {
                word.append(character)
                isInWord = true
            }
        }
        guard openQuote == nil, !isEscaped else {
            throw VMCtlError.configError("a quote isn't closed in: \(line)")
        }
        if isInWord { words.append(word) }
        return words
    }

    /// The word as is when it's plain, else in single quotes:
    /// Debian 13 → 'Debian 13'
    public static func quote(_ word: String) -> String {
        let plain = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./_-")
        if !word.isEmpty, word.unicodeScalars.allSatisfy(plain.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

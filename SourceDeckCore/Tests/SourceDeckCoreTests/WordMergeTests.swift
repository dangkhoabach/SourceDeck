import Foundation
import Testing
@testable import SourceDeckCore

/// Both changes put together, only where they can't be about the same thing.
@Suite struct WordMergeTests {
    /// Base, ours, theirs, and the result written by hand.
    private static let together: [[String]] = [
        ["let a = 1, b = 2\n", "let a = 5, b = 2\n", "let a = 1, b = 9\n", "let a = 5, b = 9\n"],
        ["func load(id: Int) -> User\n", "func fetch(id: Int) -> User\n", "func load(id: Int) -> User?\n", "func fetch(id: Int) -> User?\n"],
        ["import { a, b } from './x'\n", "import { a, b } from './y'\n", "import { a, b, c } from './x'\n", "import { a, b, c } from './y'\n"],
        ["version: 1.2.3 # stable\n", "version: 1.3.3 # stable\n", "version: 1.2.3 # beta\n", "version: 1.3.3 # beta\n"],
        ["<a href=\"/x\" class=\"b\">Home</a>\n", "<a href=\"/y\" class=\"b\">Home</a>\n", "<a href=\"/x\" class=\"b\">Start</a>\n", "<a href=\"/y\" class=\"b\">Start</a>\n"],
        ["total = price * count\n", "total = price * quantity\n", "sum = price * count\n", "sum = price * quantity\n"],
        ["The quick brown fox jumps over the dog.\n", "The slow brown fox jumps over the dog.\n", "The quick brown fox jumps over the cat.\n", "The slow brown fox jumps over the cat.\n"],
        ["timeout: 30, retries: 2\n", "timeout: 60, retries: 2\n", "timeout: 30, retries: 5\n", "timeout: 60, retries: 5\n"],
        ["if x > 0 && y > 0 {\n", "if x >= 0 && y > 0 {\n", "if x > 0 && y > 1 {\n", "if x >= 0 && y > 1 {\n"],
        ["return a + b;\n", "return a - b;\n", "return a + b; // sum\n", "return a - b; // sum\n"],
        ["Cà phê sữa đá 25000đ\n", "Cà phê sữa nóng 25000đ\n", "Cà phê sữa đá 29000đ\n", "Cà phê sữa nóng 29000đ\n"],
        ["a\r\nfoo(1, 2)\r\n", "a\r\nfoo(3, 2)\r\n", "a\r\nfoo(1, 4)\r\n", "a\r\nfoo(3, 4)\r\n"],
        ["one two\nthree four\n", "ONE two\nthree four\n", "one two\nthree FOUR\n", "ONE two\nthree FOUR\n"],
        ["color: red; margin: 4px;\n", "color: blue; margin: 4px;\n", "color: red; margin: 8px;\n", "color: blue; margin: 8px;\n"],
        ["SELECT id, name FROM users WHERE id = 1\n", "SELECT id, name FROM people WHERE id = 1\n", "SELECT id, email FROM users WHERE id = 1\n", "SELECT id, email FROM people WHERE id = 1\n"],
        ["no newline at end", "no newline at the end", "a newline at end", "a newline at the end"],
        ["print(\"hi\")\n", "print(\"hello\")\n", "log(\"hi\")\n", "log(\"hello\")\n"],
        ["x = [1, 2, 3]\n", "x = [0, 1, 2, 3]\n", "x = [1, 2, 3, 4]\n", "x = [0, 1, 2, 3, 4]\n"],
        ["public class Shop : Base\n", "public sealed class Shop : Base\n", "public class Shop : Base, IDisposable\n", "public sealed class Shop : Base, IDisposable\n"],
        ["padding(8).background(red)\n", "padding(12).background(red)\n", "padding(8).background(blue)\n", "padding(12).background(blue)\n"],
        ["key=value\n", "name=value\n", "key=other\n", "name=other\n"],
        ["## Install the app\n", "## Install this app\n", "## Installing the app\n", "## Installing this app\n"],
        ["\"port\": 80, \"host\": \"a\"\n", "\"port\": 81, \"host\": \"a\"\n", "\"port\": 80, \"host\": \"b\"\n", "\"port\": 81, \"host\": \"b\"\n"],
        ["for i in 0..<10 { run(i) }\n", "for i in 0..<20 { run(i) }\n", "for i in 0..<10 { start(i) }\n", "for i in 0..<20 { start(i) }\n"],
        ["a b c d e\n", "A b c d e\n", "a b c d E\n", "A b c d E\n"],
        ["a b c d e\n", "A b c D e\n", "a B c d E\n", "A B c D E\n"],
        ["open: 7h, close: 22h\n", "open: 6h, close: 22h\n", "open: 7h, close: 23h\n", "open: 6h, close: 23h\n"],
        ["let url = base + path\n", "var url = base + path\n", "let url = base + route\n", "var url = base + route\n"],
        ["same fix here and there\n", "same repair here and there\n", "same repair here and everywhere\n", "same repair here and everywhere\n"],
        ["fn(a, b)\n", "fn(a, b, c)\n", "fn(z, b)\n", "fn(z, b, c)\n"],
    ]

    /// Both sides changed the same words, or words that touch.
    private static let clashes: [[String]] = [
        ["a = 1\n", "a = 2\n", "a = 3\n"],
        ["a = 1\n", "a = 1 + x\n", "a = 1 + y\n"],
        ["a = 1\n", "a = 12\n", "\n"],
        ["", "x\n", "y\n"],
        ["color red\n", "color blue\n", "color green\n"],
        ["foo(a)\n", "foo(a, b)\n", "foo(a, c)\n"],
        ["foo(a)\n", "foo(b, a)\n", "foo(c, a)\n"],
        ["return x\n", "return x!\n", "return x?\n"],
        ["title: Shop\n", "title: Store\n", "title: Market\n"],
        ["1.2.3\n", "1.2.4\n", "1.2.5\n"],
        ["the old text\n", "a new line\n", "the odd line\n"],
        ["v1\n", "v2\n", "v3\n"],
        ["Giá 25000đ\n", "Giá 29000đ\n", "Giá 27000đ\n"],
        ["x\n", "x // a\n", "x // b\n"],
        ["x\n", "// a\nx\n", "// b\nx\n"],
        ["host = a\n", "host = b\n", "host = \n"],
        ["if a {\n", "if a && b {\n", "if a || c {\n"],
        ["let a = 1\n", "let a = 2\n", "let a = 1.5\n"],
        ["\"x\": 1\n", "\"x\": 2\n", "\"x\": 1,\n"],
        ["m(8)\n", "m(12)\n", "m(8.5)\n"],
        ["A\nB\n", "A\nC\n", "A\nD\n"],
        ["import a\n", "import b\n", "import c\n"],
        ["x y\n", "x z\n", "x\n"],
        ["end\n", "end.\n", "end!\n"],
        ["size: 10px\n", "size: 12px\n", "size: 1em\n"],
        ["def f():\n", "def g():\n", "def h():\n"],
        ["user.name\n", "user.fullName\n", "user.title\n"],
        ["0\n", "1\n", "2\n"],
        ["ok = true\n", "ok = false\n", "ok = nil\n"],
        ["  \n", "a\n", "b\n"],
    ]

    @Test func differentWordsOfALineComeTogether() {
        #expect(Self.together.count == 30)
        for one in Self.together {
            #expect(WordMerge.combined(base: one[0], ours: one[1], theirs: one[2]) == one[3], "\(one[0])")
            #expect(WordMerge.combined(base: one[0], ours: one[2], theirs: one[1]) == one[3], "\(one[0]) the other way round")
        }
    }

    @Test func theSameWordsGetNoSuggestion() {
        #expect(Self.clashes.count == 30)
        for one in Self.clashes {
            #expect(WordMerge.combined(base: one[0], ours: one[1], theirs: one[2]) == nil, "\(one[0])")
        }
    }

    /// One side unchanged: the other's text, exactly.
    @Test func oneSidedChangesAreThatSide() {
        for one in Self.together {
            for side in one[1...2] {
                let words = WordDiff.tokens(one[0]).map(\.text)
                let changes = WordMerge.changes(words, WordDiff.tokens(side).map(\.text))
                #expect(changes.map { WordMerge.apply($0, to: words) } == side)
            }
            #expect(WordDiff.tokens(one[3]).map(\.text).joined() == one[3])
        }
    }

    @Test func linesTooLongAreLeftAlone() {
        let base = (0..<400).map { "w\($0)" }.joined(separator: " ")
        #expect(WordMerge.combined(base: base, ours: base.replacingOccurrences(of: "w", with: "x"), theirs: base + " end") == nil)
    }
}

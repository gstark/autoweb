import Testing
import AutowebCore

@Test func keysForCharacterLettersDigitsAndPunctuation() throws {
    let a = try #require(Keys.forCharacter("a"))
    #expect(a.key == "a")
    #expect(a.code == "KeyA")
    #expect(a.keyCode == 65)
    #expect(a.text == "a")
    #expect(!a.shifted)

    let capital = try #require(Keys.forCharacter("Q"))
    #expect(capital.code == "KeyQ")
    #expect(capital.keyCode == 81)
    #expect(capital.text == "Q")
    #expect(capital.shifted)

    let seven = try #require(Keys.forCharacter("7"))
    #expect(seven.code == "Digit7")
    #expect(seven.keyCode == 55)
    #expect(!seven.shifted)

    let slash = try #require(Keys.forCharacter("/"))
    #expect(slash.code == "Slash")
    #expect(slash.keyCode == 191)

    // A shifted symbol is typed with the key under it.
    let bang = try #require(Keys.forCharacter("!"))
    #expect(bang.key == "!")
    #expect(bang.code == "Digit1")
    #expect(bang.keyCode == 49)
    #expect(bang.shifted)
    let question = try #require(Keys.forCharacter("?"))
    #expect(question.code == "Slash")
    #expect(question.shifted)
}

@Test func keysForCharacterWhitespaceAndUntypable() {
    #expect(Keys.forCharacter("\n")?.key == "Enter")
    #expect(Keys.forCharacter("\r")?.key == "Enter")
    #expect(Keys.forCharacter("\t")?.key == "Tab")
    #expect(Keys.forCharacter(" ")?.code == "Space")
    #expect(Keys.forCharacter("é") == nil)
    #expect(Keys.forCharacter("🙂") == nil)
    #expect(Keys.forCharacter("\u{7}") == nil)
}

@Test func keysParseNamedKeysAndChords() throws {
    let enter = try Keys.parse("Enter")
    #expect(enter.modifiers.isEmpty)
    #expect(enter.key.code == "Enter")
    #expect(enter.key.text == "\r")
    #expect(try Keys.parse("return").key.code == "Enter")
    #expect(try Keys.parse("PageDown").key.keyCode == 34)
    #expect(try Keys.parse("F5").key.keyCode == 116)

    let chord = try Keys.parse("Control+Shift+Tab")
    #expect(chord.modifiers.map(\.key) == ["Control", "Shift"])
    #expect(chord.key.code == "Tab")

    let aliases = try Keys.parse("cmd+option+ctrl+a")
    #expect(aliases.modifiers.map(\.modifierBit) == [Keys.meta, Keys.alt, Keys.control])
    #expect(aliases.key.code == "KeyA")

    // A lone modifier is the key itself.
    let shift = try Keys.parse("Shift")
    #expect(shift.modifiers.isEmpty)
    #expect(shift.key.modifierBit == Keys.shift)
    #expect(shift.key.location == 1)
}

@Test func keysParseTrailingPlusAndCodeNames() throws {
    let plus = try Keys.parse("+")
    #expect(plus.modifiers.isEmpty)
    #expect(plus.key.key == "+")
    #expect(plus.key.shifted)

    let metaPlus = try Keys.parse("Meta++")
    #expect(metaPlus.modifiers.map(\.key) == ["Meta"])
    #expect(metaPlus.key.key == "+")

    let keyW = try Keys.parse("KeyW")
    #expect(keyW.key.key == "w")
    #expect(keyW.key.code == "KeyW")

    let digit = try Keys.parse("Meta+Digit1")
    #expect(digit.modifiers.map(\.key) == ["Meta"])
    #expect(digit.key.key == "1")
    #expect(digit.key.code == "Digit1")
}

@Test func keysParseRejectsUnknownKeysAndModifiers() {
    #expect(throws: Failure.self) { try Keys.parse("") }
    #expect(throws: Failure.self) { try Keys.parse("Hyper+a") }
    #expect(throws: Failure.self) { try Keys.parse("NotAKey") }
    #expect(throws: Failure.self) { try Keys.parse("Meta+é") }
    #expect(throws: Failure.self) { try Keys.parse("KeyWW") }
}

@Test func keysCommandsMapMacEditingShortcuts() throws {
    func commands(_ chord: String) throws -> [String] {
        let (modifiers, key) = try Keys.parse(chord)
        return Keys.commands(key, modifiers: modifiers.reduce(0) { $0 | $1.modifierBit })
    }
    #expect(try commands("Meta+a") == ["selectAll"])
    #expect(try commands("Meta+c") == ["copy"])
    #expect(try commands("Meta+x") == ["cut"])
    #expect(try commands("Meta+v") == ["paste"])
    #expect(try commands("Meta+z") == ["undo"])
    #expect(try commands("Meta+Shift+z") == ["redo"])
    #expect(try commands("Meta+ArrowLeft") == ["moveToBeginningOfLine"])
    #expect(try commands("Meta+ArrowRight") == ["moveToEndOfLine"])
    #expect(try commands("Meta+Backspace") == ["deleteToBeginningOfLine"])
    // Only plain Meta chords are editor commands.
    #expect(try commands("Control+a").isEmpty)
    #expect(try commands("Meta+Control+a").isEmpty)
    #expect(try commands("Meta+Alt+c").isEmpty)
    #expect(try commands("Meta+Shift+a").isEmpty)
    #expect(try commands("a").isEmpty)
    #expect(Keys.clipboardCommands == ["copy", "cut", "paste"])
}

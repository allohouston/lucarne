/// The `_id`s Meteor makes with `Random.id()`: 17 characters from an alphabet without look-alikes (0/O, 1/l/I).
public enum MeteorId {
    public static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTWXYZabcdefghijkmnopqrstuvwxyz")
    private static let characters = Set(alphabet)

    public static func isValid(_ text: String) -> Bool {
        text.count == 17 && text.allSatisfy(characters.contains)
    }

    public static func make() -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<17).map { _ in alphabet.randomElement(using: &generator)! })
    }
}

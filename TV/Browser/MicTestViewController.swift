import UIKit

/// Test-only: finds out whether tvOS lets Lantern show its own keys in place of Apple's
/// keyboard and still take dictation from the remote's mic, and what dictation delivers.
/// Opened by typing "mic test" in the address bar. Two tests: a plain view that takes key
/// input with no text box, then Apple's keyboard as usual, noting what dictation delivers.
/// Everything seen is shown on screen and written to the page log. (Replacing a text box's
/// keyboard with a view of Lantern's own was tried too: tvOS spins forever, so that's out.)
final class MicTestViewController: UIViewController {
    private let status = UILabel()
    private let results = UILabel()
    private let nextButton = UIButton(type: .system)
    private let keysRow = UIStackView()
    private var test = 0
    private var field: MicTestField?
    private var keyView: MicTestKeyView?
    private var lines: [String] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .black : .white }

        let heading = UILabel()
        heading.text = "Mic test"
        heading.font = .preferredFont(forTextStyle: .title1)
        status.font = .preferredFont(forTextStyle: .headline)
        status.numberOfLines = 3
        results.font = .monospacedSystemFont(ofSize: 24, weight: .regular)
        results.textColor = .secondaryLabel
        results.numberOfLines = 14

        // Stand-ins for Lantern's own keys, to see whether they stay on screen.
        keysRow.axis = .horizontal
        keysRow.spacing = 12
        for letter in ["Q", "W", "E", "R", "T", "Y"] {
            let key = UIButton(type: .system)
            key.setTitle(letter, for: .normal)
            key.addAction(UIAction { [weak self] _ in self?.typed(letter) }, for: .primaryActionTriggered)
            keysRow.addArrangedSubview(key)
        }
        nextButton.addAction(UIAction { [weak self] _ in self?.advance() }, for: .primaryActionTriggered)

        let stack = UIStackView(arrangedSubviews: [heading, status, keysRow, results, nextButton])
        stack.axis = .vertical
        stack.spacing = 30
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 120),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -120),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 80),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
            results.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Test-only launches can start at a later test.
        if test == 0 { start(test: max(1, min(2, UserDefaults.standard.integer(forKey: "LanternMicTest")))) }
    }

    private func start(test number: Int) {
        test = number
        lines = []
        results.text = ""
        field?.resignFirstResponder()
        field?.removeFromSuperview()
        keyView?.resignFirstResponder()
        keyView?.removeFromSuperview()
        nextButton.setTitle(number < 2 ? "Next test" : "Done", for: .normal)

        if number == 1 {
            status.text = "Test 1 of 2: a plain view taking key input, no text box at all.\nHold the mic button on the remote, say a sentence, then let go."
            let plain = MicTestKeyView()
            plain.onEvent = { [weak self] in self?.note($0) }
            view.addSubview(plain)
            keyView = plain
            plain.becomeFirstResponder()
        } else {
            status.text = "Test 2 of 2: Apple's keyboard as usual, noting what dictation delivers.\nHold the mic button on the remote, say a sentence, let go, then press Back."
            let box = MicTestField()
            box.onEvent = { [weak self] in self?.note($0) }
            box.placeholder = "What you say shows up here"
            box.font = .preferredFont(forTextStyle: .title3)
            box.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(box)
            NSLayoutConstraint.activate([
                box.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 120),
                box.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -120),
                box.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -100),
            ])
            field = box
            box.becomeFirstResponder()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.note(self.systemKeyboardShowing() ? "Apple's keyboard appeared" : "Apple's keyboard did not appear")
        }
    }

    private func advance() {
        if test < 2 {
            start(test: test + 1)
        } else {
            field?.resignFirstResponder()
            keyView?.resignFirstResponder()
            dismiss(animated: true)
        }
    }

    private func typed(_ letter: String) {
        field?.insertText(letter)
        note("Own key pressed: \(letter)")
    }

    private func note(_ line: String) {
        let stamp = Date().formatted(date: .omitted, time: .standard)
        lines.append("\(stamp)  \(line)")
        results.text = lines.suffix(12).joined(separator: "\n")
        PageHealthLog.record("mictest", url: nil, detail: "test \(test): \(line)")
    }

    /// Whether tvOS has put its keyboard screen over this one.
    private func systemKeyboardShowing() -> Bool {
        var top: UIViewController = self
        while let presented = top.presentedViewController { top = presented }
        let name = String(describing: type(of: top))
        return top !== self && (name.contains("SystemInput") || name.contains("Keyboard"))
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.type == .menu }) {
            field?.resignFirstResponder()
            keyView?.resignFirstResponder()
            dismiss(animated: true)
        } else {
            super.pressesEnded(presses, with: event)
        }
    }
}

/// A text box that reports everything dictation sends it.
final class MicTestField: UITextField {
    var onEvent: ((String) -> Void)?

    override func insertText(_ text: String) {
        onEvent?("insertText \"\(text)\"")
        super.insertText(text)
    }

    override func insertDictationResult(_ dictationResult: [UIDictationPhrase]) {
        let described = dictationResult.map { phrase in
            let alternatives = phrase.alternativeInterpretations ?? []
            return "\"\(phrase.text)\"" + (alternatives.isEmpty ? "" : " or " + alternatives.joined(separator: " / "))
        }
        onEvent?("dictation result: " + described.joined(separator: " "))
        super.insertText(dictationResult.map(\.text).joined())
    }

    override func dictationRecordingDidEnd() {
        onEvent?("recording ended")
    }

    override func dictationRecognitionFailed() {
        onEvent?("recognition failed")
    }
}

/// A view with no text box that only takes key input, to see whether the mic reaches it.
final class MicTestKeyView: UIView, UIKeyInput {
    var onEvent: ((String) -> Void)?

    var hasText: Bool { false }
    override var canBecomeFirstResponder: Bool { true }

    func insertText(_ text: String) {
        onEvent?("insertText \"\(text)\"")
    }

    func deleteBackward() {
        onEvent?("delete")
    }

    @objc func dictationRecordingDidEnd() {
        onEvent?("recording ended")
    }
}

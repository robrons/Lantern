import UIKit

/// Let the native keyboard own the draft, selection and provisional speech.
/// A pause or a mic release can end a phrase without ending this edit.
final class TextEntryViewController: UIViewController, UITextFieldDelegate {
    enum Exit {
        case done
        case back
    }

    private let prompt: String
    private let initialText: String
    private let inputType: String
    private let completion: (String, Exit) -> Void
    private let field = UITextField()
    private var finished = false

    init(prompt: String, text: String, inputType: String, completion: @escaping (String, Exit) -> Void) {
        self.prompt = prompt
        self.initialText = text
        self.inputType = inputType
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Follows the TV's light or dark look, so Apple's keyboard letters stay readable.
        view.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor.black.withAlphaComponent(0.7) : UIColor.white.withAlphaComponent(0.7) }

        let title = UILabel()
        title.text = prompt.isEmpty ? "Enter Text" : prompt
        title.font = .preferredFont(forTextStyle: .title2)
        title.textColor = .label
        title.textAlignment = .center
        title.numberOfLines = 2

        field.text = initialText
        field.placeholder = prompt.isEmpty ? nil : prompt
        field.delegate = self
        field.clearsOnBeginEditing = false
        field.clearsOnInsertion = false
        field.isSecureTextEntry = inputType == "password"
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        switch inputType {
        case "email": field.keyboardType = .emailAddress
        case "url": field.keyboardType = .URL
        case "number", "tel": field.keyboardType = .numbersAndPunctuation
        case "search": field.returnKeyType = .search
        default: break
        }

        let tip = UILabel()
        tip.text = "Hold the mic again to add more. Choose Done or Search when you’re finished."
        tip.font = .preferredFont(forTextStyle: .footnote)
        tip.textColor = .secondaryLabel
        tip.textAlignment = .center
        tip.numberOfLines = 2

        let stack = UIStackView(arrangedSubviews: [title, field, tip])
        stack.axis = .vertical
        stack.spacing = 40
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.widthAnchor.constraint(equalToConstant: 1100),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !finished else { return }
        field.becomeFirstResponder()
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] { [field] }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        // Reopening a draft should continue at the end. Never reset the caret
        // during editing, including when the user selects words to replace.
        guard !initialText.isEmpty, inputType == "text" || inputType == "search" else { return }
        let end = textField.endOfDocument
        textField.selectedTextRange = textField.textRange(from: end, to: end)
    }

    /// Test-only: acts as if dictation had inserted `text`, in pieces as tvOS can, optionally
    /// without the field's change events.
    func simulateDictation(_ text: String, pieces: Int = 1, quietly: Bool = false) {
        let words = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        let chunks = max(1, min(words.count, pieces))
        let size = max(1, (words.count + chunks - 1) / chunks)
        for (index, start) in stride(from: 0, to: words.count, by: size).enumerated() {
            let piece = (start == 0 ? "" : " ") + words[start..<min(words.count, start + size)].joined(separator: " ")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6 * Double(index)) { [weak self] in
                guard let self, !self.finished else { return }
                if quietly { self.field.text = (self.field.text ?? "") + piece } else { self.field.insertText(piece) }
            }
        }
    }

    /// Test-only: types one letter, as the on-screen keyboard does.
    func simulateKeyPress(_ letter: String) {
        field.insertText(letter)
    }

    #if targetEnvironment(simulator)
    func simulateExit(_ exit: Exit) {
        if exit == .done { _ = textFieldShouldReturn(field) }
        else { textFieldDidEndEditing(field, reason: .cancelled) }
    }
    #endif

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        finish(.done)
        return true
    }

    func textFieldDidEndEditing(_ textField: UITextField, reason: UITextField.DidEndEditingReason) {
        // The system keyboard can consume Back itself. In that case we only
        // receive this delegate call. Leave the edit in the page without Enter.
        finish(.back)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.type == .menu }) {
            finish(.back)
        } else {
            super.pressesEnded(presses, with: event)
        }
    }

    private func finish(_ exit: Exit) {
        guard !finished else { return }
        finished = true
        let text = field.text ?? ""
        PageHealthLog.record("typing", url: nil, detail: exit == .done ? "Done" : "Back")
        // Dismissing from the page below also closes the system keyboard if it's still up.
        let presenter = presentingViewController
        if field.isFirstResponder { field.resignFirstResponder() }
        presenter?.dismiss(animated: true) { [completion] in completion(text, exit) }
    }
}

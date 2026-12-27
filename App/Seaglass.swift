import SwiftUI
import UIKit
import PhotosUI

enum Seaglass {
    static let uiAccent = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.36, green: 0.63, blue: 1.00, alpha: 1)
            : lightAccent
    }
    /// Its words lie on the glass of the bars and on iOS's grey buttons. On those the older blue has 3.9 to 4.6 to 1, this one at least 4.5.
    private static let lightAccent: UIColor = {
        if #available(iOS 27, *) { return UIColor(red: 0.00, green: 0.353, blue: 0.776, alpha: 1) }
        return UIColor(red: 0.00, green: 0.396, blue: 0.863, alpha: 1)
    }()
    // Build 59: the Companion's blue, so the phone and the PC look like one app.
    static let accent = Color(uiColor: uiAccent)
    /// Text and symbols drawn on a solid accent fill.
    static let uiOnAccent = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 0.06, alpha: 1) : .white
    }
    static let onAccent = Color(uiColor: uiOnAccent)
    /// The same where the words were white in both looks.
    static let onTint: Color = {
        if #available(iOS 27, *) { return onAccent }
        return .white
    }()
    /// The filled button of the pages made with UIKit. iOS's own blue has 3.5 to 1 under its white words.
    static func filled() -> UIButton.Configuration {
        var button = UIButton.Configuration.borderedProminent()
        if #available(iOS 27, *) {
            button.baseBackgroundColor = uiAccent
            button.baseForegroundColor = uiOnAccent
        }
        return button
    }
    /// The pale blue button of the pages made with UIKit. In the dark look the app's blue has 3.4 to 1 on that ground, so there its words are white.
    static func pale() -> UIButton.Configuration {
        var button = UIButton.Configuration.tinted()
        if #available(iOS 27, *) { button.baseForegroundColor = uiOnPale }
        return button
    }
    /// White in the dark look, the app's blue in the light one.
    private static let uiOnPale = UIColor { traits in
        traits.userInterfaceStyle == .dark ? .white : uiAccent.resolvedColor(with: traits)
    }
    static let onPale = Color(uiColor: uiOnPale)

    // The "Plain light" background.
    static let canvas = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.10, alpha: 1)
            : UIColor(red: 0.93, green: 0.95, blue: 0.98, alpha: 1)
    })

    /// Frosted glass for bars, panes and sheets. With Reduce Transparency on it is a solid panel.
    /// Over your own photo it is iOS's thicker glass from iOS 27 on: a dark photo made the thinner one so grey that blue words had 3 to 1.
    static func glass(_ reduceTransparency: Bool, over background: BackgroundChoice = .sample) -> AnyShapeStyle {
        if reduceTransparency { return AnyShapeStyle(panel) }
        if #available(iOS 27, *), background == .photo { return AnyShapeStyle(.thickMaterial) }
        return AnyShapeStyle(.regularMaterial)
    }
    static let hairline = Color.primary.opacity(0.10)

    /// Red, orange, green and teal for words. On a light page iOS's plain ones are too faint to read (3.6 to 1 and about 2.2 to 1),
    /// so from iOS 27 on words take the stronger ones that iOS keeps for "Increase Contrast".
    /// Red also stands on the glass of the bars, where the stronger one still has only 3.5 to 1. So on a light page it is a darker one.
    static let uiRed: UIColor = {
        guard #available(iOS 27, *) else { return .systemRed }
        let strong = words(.systemRed)
        return UIColor { traits in traits.userInterfaceStyle == .dark ? strong.resolvedColor(with: traits) : darkRed }
    }()
    private static let darkRed = UIColor(red: 0.80, green: 0.00, blue: 0.09, alpha: 1)
    /// The red word on a question's button ("Delete"). iOS's own red has 2.1 to 3.4 to 1 on that grey button, this one at least 4.5. See `QuestionRed`.
    static let uiQuestionRed = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.00, green: 0.68, blue: 0.68, alpha: 1)
            : UIColor(red: 0.64, green: 0.00, blue: 0.07, alpha: 1)
    }
    static let uiOrange = words(.systemOrange), uiGreen = words(.systemGreen), uiTeal = words(.systemTeal), uiPurple = words(.systemPurple)
    /// The grey words of a filled button that is off.
    static let offWords = Color(uiColor: words(.secondaryLabel))
    static let red = Color(uiColor: uiRed), orange = Color(uiColor: uiOrange), green = Color(uiColor: uiGreen), teal = Color(uiColor: uiTeal)
    /// Under white words: a filled button that deletes. The same red in both looks.
    static let redFill: Color = {
        if #available(iOS 27, *) { return Color(uiColor: darkRed) }
        return .red
    }()
    /// Blue words and buttons on pages that had iOS's own blue: that one has 3.5 to 1 on a light page.
    static let uiBlue: UIColor = {
        if #available(iOS 27, *) { return uiAccent }
        return .systemBlue
    }()
    static let blue = Color(uiColor: uiBlue)
    /// The grey second line inside a blue button. The plain `.secondary` makes it a pale blue there, 2.5 to 1.
    static var grey: AnyShapeStyle {
        if #available(iOS 27, *) { return AnyShapeStyle(Color.secondary) }
        return AnyShapeStyle(.secondary)
    }
    /// The faint grey of small signs like the "/" between folders: 1.7 to 1 on a light page, so from iOS 27 on the next stronger grey.
    static var faint: HierarchicalShapeStyle {
        if #available(iOS 27, *) { return .secondary }
        return .tertiary
    }

    private static func words(_ plain: UIColor) -> UIColor {
        guard #available(iOS 27, *) else { return plain }
        return UIColor { traits in plain.resolvedColor(with: traits.modifyingTraits { $0.accessibilityContrast = .high }) }
    }

    static let panel = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 0.15, alpha: 1) : .white
    })
}

// Build 59: bars are full-width glass docked edge to edge, not floating rounded cards.
// The glass also runs under the status bar or the home indicator when the bar touches that edge.
private struct SeaglassSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject private var background = AppBackground.shared

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Seaglass.glass(reduceTransparency, over: background.shown))
            .overlay(alignment: .top) {
                Rectangle().fill(Seaglass.hairline).frame(height: 0.5).allowsHitTesting(false)
            }
    }
}

extension View {
    func seaglassSurface() -> some View { modifier(SeaglassSurface()) }
    /// The word of a button that takes something away, in the red that can be read on every bar and page. While the button is off, iOS's own pale one stays.
    func redWord() -> some View { modifier(RedWord()) }
    /// For a list with buttons that have a symbol. Since iOS 27 such a button keeps its blue symbol and its black or white word while it is
    /// off. With this both are grey then, as iOS does it for a button without a symbol. While it is on, nothing changes.
    @ViewBuilder func greyWhileOff() -> some View {
        if #available(iOS 27, *) { labelStyle(GreyWhileOff()) } else { self }
    }
    /// The words on a filled button in the app's blue: dark ones in the dark look, where that blue is a light one. While the button is off they are grey.
    func onAccentWords() -> some View { modifier(OnAccentWords()) }
    /// A filled button that can still be read while it is off, like "Sent to …" in the viewer: iOS's own has 1.2 to 1 there in the light look.
    func filledButton() -> some View { modifier(FilledButton()) }
    /// The words on a pale blue button, as `Seaglass.pale()` for the pages made with UIKit.
    func onPaleWords() -> some View { modifier(OnPaleWords()) }
    /// For a page that opens at half height. It lies on iOS's glass, and in the dark look a bright model or list behind it
    /// made it so light that its words couldn't be read. There it gets the solid colour that iOS gives the same page at full height.
    /// The viewer's pages also have it on their list, so that nothing of the page around the list lies over it.
    func solidInTheDark() -> some View { modifier(SolidInTheDark()) }
    /// Directly behind a question of iOS (`.alert`, `.confirmationDialog`), with `accentOnEveryPage()` directly before it. iOS gives
    /// the words on the question's buttons the colour around it. In the dark look the app's blue has 1.6 to 3.5 to 1 on
    /// those buttons, so there they are white. What the question lies on keeps its blue.
    @ViewBuilder func questionWords() -> some View {
        if #available(iOS 27, *) { tint(Seaglass.onPale) } else { self }
    }
    /// The app's blue for every page, also for those that open over the main screen.
    @ViewBuilder func accentOnEveryPage() -> some View {
        if #available(iOS 27, *) { tint(Seaglass.accent) } else { self }
    }
}

/// The red word on the button of a question. SwiftUI has no way to it: `tint`, `foregroundStyle` and a coloured text leave it as pale as
/// it is (tried on iOS 27.2.1). UIKit keeps its colour as "titleTextColor" of the button's action, so every question of the app gets the
/// clearer red just before it comes. If UIKit hasn't got that name any more, iOS's own red stays.
/// A question at its button doesn't darken the page behind it. In the dark look its glass is so light that no red can be read
/// there, so then it gets the darker glass that iOS keeps for "Increase Contrast". A solid colour doesn't do: on the grey boxes of
/// Settings it has no edge, and a question that grows out of a button in the top bar doesn't take it (tried on iOS 27.2.1).
enum QuestionRed {
    private static let name = "titleTextColor"

    /// Once, when the app starts.
    @MainActor static func start() {
        guard #available(iOS 27, *), class_getInstanceVariable(UIAlertAction.self, "_" + name) != nil else { return }
        let questions: AnyClass = UIAlertController.self
        let comes = #selector(UIViewController.viewWillAppear(_:)), comesInRed = #selector(UIAlertController.comesInClearRed(_:))
        guard let theirs = class_getInstanceMethod(questions, comes), let ours = class_getInstanceMethod(questions, comesInRed) else { return }
        // Only questions may change. Without a `viewWillAppear` of their own, an exchange would reach every page of the app.
        if class_addMethod(questions, comes, method_getImplementation(ours), method_getTypeEncoding(ours)) {
            class_replaceMethod(questions, comesInRed, method_getImplementation(theirs), method_getTypeEncoding(theirs))
        } else {
            method_exchangeImplementations(theirs, ours)
        }
    }
    @MainActor static func value(of action: UIAlertAction, key: String = name) -> UIColor? {
        NXActionValue(action, key) as? UIColor
    }
    @discardableResult
    @MainActor static func color(_ question: UIAlertController, key: String = name) -> Bool {
        let red = question.actions.filter { $0.style == .destructive }
        guard !red.isEmpty else { return false }
        for action in red {
            guard NXTryActionValue(action, key, Seaglass.uiQuestionRed) else { return false }
        }
        // The page that asks knows the look. The question itself gets it only when it is on the screen.
        let look = (question.presentingViewController ?? question).traitCollection.userInterfaceStyle
        if look == .dark { question.popoverPresentationController?.traitOverrides.accessibilityContrast = .high }
        return true
    }
}

private extension UIAlertController {
    /// Since `QuestionRed.start()` iOS calls this one, and this one calls iOS's own.
    @objc func comesInClearRed(_ animated: Bool) {
        QuestionRed.color(self)
        comesInClearRed(animated)
    }
}

extension UIView {
    /// The app's blue for a page made with UIKit and for the buttons on it, as `accentOnEveryPage()` for the others.
    func accentOnEveryButton() {
        if #available(iOS 27, *) { tintColor = Seaglass.uiAccent }
    }
}

private struct RedWord: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        if #available(iOS 27, *), isEnabled { content.foregroundStyle(Seaglass.red) } else { content }
    }
}

private struct GreyWhileOff: LabelStyle {
    func makeBody(configuration: Configuration) -> some View { Row(label: configuration) }

    private struct Row: View {
        let label: LabelStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled

        /// Both are the list's own label, so the symbol and the word stay at their places.
        var body: some View {
            if isEnabled { Label(label) } else {
                Label { label.title.foregroundStyle(Color.primary.tertiary) } icon: { label.icon.foregroundStyle(Color.primary.tertiary) }
            }
        }
    }
}

private struct OnAccentWords: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        if #available(iOS 27, *) {
            content.foregroundStyle(isEnabled ? AnyShapeStyle(Seaglass.onAccent) : AnyShapeStyle(Seaglass.offWords))
        } else { content }
    }
}

private struct FilledButton: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        if #available(iOS 27, *), !isEnabled { content.buttonStyle(OffButton()) } else { content.buttonStyle(.borderedProminent) }
    }
}

/// As large as iOS's filled button, with the grey words on a light grey ground.
private struct OffButton: ButtonStyle {
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let large = controlSize == .large
        configuration.label
            .foregroundStyle(Seaglass.offWords)
            .padding(.horizontal, large ? 20 : 12)
            .padding(.vertical, large ? 14 : 6)
            .frame(minHeight: large ? 50 : 34)
            .background(Color(uiColor: .quaternarySystemFill), in: Capsule())
    }
}

private struct OnPaleWords: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if #available(iOS 27, *), isEnabled, colorScheme == .dark { content.foregroundStyle(.white) } else { content }
    }
}

private struct SolidInTheDark: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if #available(iOS 27, *) {
            content
                // On the viewer's pages, which UIKit opens, a list's own ground probably lay over this colour: they were #3B3B3D
                // at half height, and Info and Connection #1C1C1E.
                .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
                .background {
                    if colorScheme == .dark { Color(uiColor: .systemGroupedBackground).ignoresSafeArea() }
                }
        } else { content }
    }
}

// MARK: - Background behind the glass (build 59)

enum BackgroundChoice: String, CaseIterable, Identifiable {
    case sample, plain, photo
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sample: return "Sample"
        case .plain: return "Plain light"
        case .photo: return "My photo"
        }
    }
}

/// The picture behind the app. A chosen photo is copied into the app's own storage and stays on this iPhone.
@MainActor
final class AppBackground: ObservableObject {
    static let shared = AppBackground()
    static let choiceKey = "appBackground"
    static let maxSide: CGFloat = 2400

    @Published var choice: BackgroundChoice {
        didSet { defaults.set(choice.rawValue, forKey: Self.choiceKey) }
    }
    @Published private(set) var photo: UIImage?

    private let defaults: UserDefaults
    let photoURL: URL

    init(defaults: UserDefaults = .standard, folder: URL? = nil) {
        self.defaults = defaults
        let base = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Background", isDirectory: true)
        photoURL = base.appendingPathComponent("background.jpg")
        let saved = (try? Data(contentsOf: photoURL)).flatMap { UIImage(data: $0) }
        photo = saved
        let stored = defaults.string(forKey: Self.choiceKey).flatMap(BackgroundChoice.init(rawValue:)) ?? .sample
        choice = (stored == .photo && saved == nil) ? .sample : stored
    }

    /// What is drawn now: a missing photo falls back to the sample.
    var shown: BackgroundChoice { choice == .photo && photo == nil ? .sample : choice }

    /// Saves a picked photo (made smaller when it is very large) and shows it.
    @discardableResult
    func setPhoto(_ data: Data) -> Bool {
        guard let image = UIImage(data: data) else { return false }
        let scaled = Self.fit(image, maxSide: Self.maxSide)
        guard let jpeg = scaled.jpegData(compressionQuality: 0.85) else { return false }
        do {
            try FileManager.default.createDirectory(at: photoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try jpeg.write(to: photoURL, options: .atomic)
        } catch {
            NSLog("Background photo not saved: %@", error.localizedDescription)
            return false
        }
        photo = scaled
        choice = .photo
        return true
    }

    func removePhoto() {
        try? FileManager.default.removeItem(at: photoURL)
        photo = nil
        if choice == .photo { choice = .sample }
    }

    nonisolated static func fit(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxSide, longest > 0 else { return image }
        let scale = maxSide / longest
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

/// Settings > Background > Choose photo: the system photo picker, which needs no Photos permission.
struct BackgroundPhotoPicker: ViewModifier {
    @Binding var isPresented: Bool
    @State private var item: PhotosPickerItem?

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $isPresented, selection: $item, matching: .images, preferredItemEncoding: .compatible)
            .onChange(of: item) { _, picked in
                guard let picked else { return }
                item = nil
                Task { @MainActor in
                    if let data = try? await picked.loadTransferable(type: Data.self) {
                        AppBackground.shared.setPhoto(data)
                    }
                }
            }
    }
}

/// Drawn behind everything, edge to edge.
struct SeaglassBackdrop: View {
    @ObservedObject var background = AppBackground.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            switch background.shown {
            case .plain:
                Seaglass.canvas
            case .photo:
                if let photo = background.photo {
                    Color.clear.overlay {
                        Image(uiImage: photo).resizable().scaledToFill()
                    }.clipped()
                } else {
                    SampleLandscape()
                }
            case .sample:
                SampleLandscape()
            }
            if colorScheme == .dark && background.shown != .plain {
                Color.black.opacity(0.35)
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// The sample background: a soft sky over green hills, drawn so the app needs no picture file.
struct SampleLandscape: View {
    private static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                LinearGradient(stops: [
                    .init(color: Self.rgb(0x6FA6DE), location: 0),
                    .init(color: Self.rgb(0xAECDEE), location: 0.34),
                    .init(color: Self.rgb(0xF1DCCB), location: 0.60),
                    .init(color: Self.rgb(0xEAD2BD), location: 1)
                ], startPoint: .top, endPoint: .bottom)
                Ellipse().fill(Self.rgb(0xA7C6B0))
                    .frame(width: w * 1.26, height: h * 0.235)
                    .position(x: w * 0.50, y: h * 0.92)
                Ellipse().fill(Self.rgb(0x557F6C))
                    .frame(width: w * 0.99, height: h * 0.27)
                    .position(x: w * 0.92, y: h * 1.06)
                Ellipse().fill(Self.rgb(0x6F9C84))
                    .frame(width: w * 1.10, height: h * 0.31)
                    .position(x: w * 0.18, y: h * 1.04)
                Ellipse()
                    .fill(EllipticalGradient(colors: [Color(red: 1, green: 0.886, blue: 0.745).opacity(0.95), .clear],
                                             center: .center, startRadiusFraction: 0, endRadiusFraction: 0.35))
                    .frame(width: w * 1.2, height: h * 0.44)
                    .position(x: w * 0.72, y: h * 0.40)
            }
        }
    }
}

/// App-owned transitions only. System motion preferences always take priority.
enum Motion: String, CaseIterable {
    case standard = "Default", light = "Light", disabled = "Disabled"
    static let key = "appMotion.v1"

    static var current: Motion {
        UserDefaults.standard.string(forKey: key).flatMap(Motion.init(rawValue:)) ?? .standard
    }

    func animation(_ standard: Animation) -> Animation? {
        switch self {
        case .standard: return standard
        case .light: return .easeInOut(duration: 0.2)
        case .disabled: return nil
        }
    }

    func spring(_ reduceMotion: Bool) -> Animation? {
        animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.38, dampingFraction: 0.86))
    }

    func bouncy(_ reduceMotion: Bool) -> Animation? {
        #if DEBUG
        let reduceMotion = reduceMotion || SlideCheck.reduceMotion
        #endif
        return animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.5, dampingFraction: 0.68))
    }

    func quick(_ reduceMotion: Bool) -> Animation? {
        animation(reduceMotion ? .easeInOut(duration: 0.15) : .snappy(duration: 0.25))
    }

    func bar(_ reduceMotion: Bool, edge: Edge = .bottom) -> AnyTransition {
        if self == .disabled { return .identity }
        return reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }

    func duration(_ normal: TimeInterval, reduceMotion: Bool) -> TimeInterval {
        if reduceMotion || self == .disabled { return 0 }
        return self == .light ? 0.2 : normal
    }

    @MainActor static func glide(_ seconds: TimeInterval) -> TimeInterval {
        current.duration(seconds, reduceMotion: UIAccessibility.isReduceMotionEnabled)
    }
}

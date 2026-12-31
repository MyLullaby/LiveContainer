//
//  Extensions.swift
//  LiveContainer
//
//  Created by s s on 2026/12/26.
//
import SwiftUI
import Combine

extension Color {
    func readableTextColor() -> Color {
        let color = Color(.systemBackground)
        let percentage = 0.5
        
        // https://stackoverflow.com/a/78649412
        let components1 = UIColor(self).cgColor.components!
        var bgR: CGFloat = 0, bgG: CGFloat = 0, bgB: CGFloat = 0, bgA: CGFloat = 0
        UIColor(color).getRed(&bgR, green: &bgG, blue: &bgB, alpha: &bgA)
        var red = (1.0 - percentage) * components1[0] + percentage * bgR
        var green = (1.0 - percentage) * components1[1] + percentage * bgG
        var blue = (1.0 - percentage) * components1[2] + percentage * bgB
        //var alpha = (1.0 - percentage) * components1[3] + percentage * bgA
        //UIColor(mix(with: Color(.systemBackground), by: 0.5)).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        
        let brightness = (0.2126*red + 0.7152*green + 0.0722*blue);
        let brightnessOffset = brightness < 0.5 ? 0.4 : -0.4
        red = min(Double(red) + brightnessOffset, 1.0)
        green = min(Double(green) + brightnessOffset, 1.0)
        blue = min(Double(blue) + brightnessOffset, 1.0)

        return Color(red: red, green: green, blue: blue)
    }
}

final class SearchContext: ObservableObject {
    // The search field observes keystrokes. Only a settled query should
    // invalidate the application list or the contents of every source.
    final class Input: ObservableObject {
        @Published var query = ""
    }

    let input = Input()
    @Published private(set) var debouncedQuery = ""
    private(set) var isTyping = false
    private var subscription: AnyCancellable?

    init() {
        subscription = input.$query
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .seconds(0.2), scheduler: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self, self.debouncedQuery != value else { return }
                self.isTyping = true
                self.debouncedQuery = value
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.isTyping = false
                }
            }
    }
}

struct LCSearchField: ViewModifier {
    @ObservedObject var input: SearchContext.Input
    var placement: SearchFieldPlacement = .automatic

    func body(content: Content) -> some View {
        content.searchable(text: $input.query, placement: placement)
    }
}

struct BasicButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

extension NSNotification {
    static let InstallAppNotification = Notification.Name.init("InstallAppNotification")
}


extension String {
    func localizeWithFormat(_ arguments: CVarArg...) -> String {
        String(format: self.loc, locale: Locale.current, arguments: arguments)
    }
}

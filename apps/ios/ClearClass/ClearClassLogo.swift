import SwiftUI

struct ClearClassLogo: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(red: 0.063, green: 0.047, blue: 0.075))
            .overlay {
                HStack(spacing: 4) {
                    bar(height: 9)
                    bar(height: 18)
                    bar(height: 28)
                    bar(height: 18)
                    bar(height: 9)
                }
                .foregroundStyle(ClearClassTheme.pinkLight)
            }
            .frame(width: 40, height: 40)
            .accessibilityLabel("ClearClass")
    }

    private func bar(height: CGFloat) -> some View {
        Capsule().frame(width: 2.5, height: height)
    }
}

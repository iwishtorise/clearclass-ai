import SwiftUI
enum ClearClassTheme { static let pink = Color(red: 0.929, green: 0.31, blue: 0.584); static let pinkLight = Color(red: 1, green: 0.64, blue: 0.79) }
struct GlassCard<Content: View>: View { @ViewBuilder var content: Content; var body: some View { content.padding(18).frame(maxWidth: .infinity, alignment: .leading).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22)).overlay(RoundedRectangle(cornerRadius: 22).stroke(ClearClassTheme.pink.opacity(0.2))).frame(maxWidth: .infinity, alignment: .leading) } }

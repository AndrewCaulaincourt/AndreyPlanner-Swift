import SwiftUI
import AppKit
#if canImport(PlannerCore)
import PlannerCore
#endif

enum PlannerTheme {
    static let blue = Color(red:0.025,green:0.45,blue:0.97)
    static func project(_ name:String) -> Color {
        let colors:[Color] = [.blue,.pink,.orange,.purple,.teal,.green]
        if name == "Личное" { return .green }; if name == "Учёба" { return .orange }
        if name == "MindFlow" { return .blue }
        let hash = name.unicodeScalars.reduce(UInt64(0)) { ($0 &* 31) &+ UInt64($1.value) }
        return colors[Int(hash % UInt64(colors.count))]
    }
    static func duration(_ value:Int) -> String {
        if value < 60 { return "\(value) мин" }
        return "\(value/60) ч" + (value%60 == 0 ? "" : " \(value%60) мин")
    }
    static func dateLabel(_ date:Date,format:String) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier:"ru_RU")
        f.calendar = Calendar(identifier:.gregorian); f.dateFormat = format; return f.string(from:date)
    }
}

struct WorkspaceBackground:View {
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        (scheme == .dark ? Color(red:0.070,green:0.073,blue:0.09) : Color(red:0.960,green:0.965,blue:0.980))
            .ignoresSafeArea()
    }
}
struct PlannerCard<Content:View>:View {
    @Environment(\.colorScheme) private var scheme
    let padding:CGFloat
    let content:Content
    init(padding:CGFloat = 22,@ViewBuilder content:()->Content) { self.padding = padding; self.content = content() }
    var body:some View {
        content.padding(padding).frame(maxWidth:.infinity,alignment:.leading)
            .background(scheme == .dark ? Color(red:0.115,green:0.12,blue:0.14) : Color.white)
            .clipShape(RoundedRectangle(cornerRadius:21,style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:21,style:.continuous).strokeBorder(Color.primary.opacity(scheme == .dark ? 0.08 : 0.055)))
            .shadow(color:.black.opacity(scheme == .dark ? 0 : 0.025),radius:10,x:0,y:4)
    }
}
struct IconTile:View {
    var symbol:String; var tint:Color = .blue; var size:CGFloat = 28
    var body:some View {
        Image(systemName:symbol).font(.system(size:size*0.48,weight:.medium))
            .foregroundStyle(tint).frame(width:size,height:size)
            .background(tint.opacity(0.11),in:RoundedRectangle(cornerRadius:size*0.30,style:.continuous))
            .accessibilityHidden(true)
    }
}
struct PlannerPrimaryStyle:ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration:Configuration) -> some View {
        configuration.label.font(.system(size:13,weight:.semibold))
            .padding(.horizontal,17).padding(.vertical,12)
            .foregroundStyle(isEnabled ? Color.white : Color.secondary)
            .background(isEnabled ? PlannerTheme.blue.opacity(configuration.isPressed ? 0.75 : 1) : Color.secondary.opacity(0.16),
                        in:RoundedRectangle(cornerRadius:11,style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:11,style:.continuous)
                .strokeBorder(Color.primary.opacity(isEnabled ? 0 : 0.08)))
    }
}
struct MetadataBadge:View {
    var text:String; var color:Color = .secondary; var accessibilityText:String? = nil
    var body:some View {
        Text(text).font(.system(size:11,weight:.medium)).lineLimit(1)
            .padding(.horizontal,8).padding(.vertical,5).foregroundStyle(color)
            .background(color.opacity(0.09),in:RoundedRectangle(cornerRadius:6,style:.continuous))
            .accessibilityLabel(accessibilityText ?? text)
    }
}
struct EmptyState:View {
    var symbol:String; var title:String; var text:String
    var body:some View {
        VStack(spacing:13) {
            Image(systemName:symbol).font(.system(size:33,weight:.light)).foregroundStyle(PlannerTheme.blue)
                .frame(width:66,height:66).background(PlannerTheme.blue.opacity(0.075),in:RoundedRectangle(cornerRadius:21))
                .accessibilityHidden(true)
            Text(title).font(.system(size:18,weight:.semibold))
            Text(text).font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4)
                .multilineTextAlignment(.center).frame(maxWidth:340)
        }.padding(.vertical,40).frame(maxWidth:.infinity)
    }
}
struct FieldCaption<Content:View>:View {
    let title:String; let content:Content
    init(_ title:String,@ViewBuilder content:()->Content) { self.title = title; self.content = content() }
    var body:some View {
        VStack(alignment:.leading,spacing:7) {
            Text(title).font(.system(size:12)).foregroundStyle(.secondary)
            content
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

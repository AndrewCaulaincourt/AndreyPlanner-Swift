import SwiftUI
import AppKit
#if canImport(PlannerCore)
import PlannerCore
#endif

struct PlannerLayoutMetrics:Equatable,Sendable {
    static let minimumViewport = CGSize(width:900,height:660)
    static let maximumScale:CGFloat = 1.24

    let expansion:CGFloat
    let viewport:CGSize

    init(viewport:CGSize) {
        self.viewport = viewport
        let widthProgress = (viewport.width - 960) / 720
        let heightProgress = (viewport.height - 660) / 320
        expansion = max(0,min(1,min(widthProgress,heightProgress)))
    }

    var scale:CGFloat { 1 + expansion * (Self.maximumScale - 1) }
    var sidebarMinimum:CGFloat { 205 + expansion * 35 }
    var sidebarIdeal:CGFloat { 225 + expansion * 75 }
    var sidebarMaximum:CGFloat { 280 + expansion * 80 }
    var controlSize:ControlSize { scale >= 1.15 ? .large : .regular }
    var pageHorizontalInset:CGFloat { scaled(28) }
    var pageVerticalInset:CGFloat { scaled(18) }
    var pageSectionSpacing:CGFloat { scaled(18) }
    var pageContentMaximum:CGFloat { scaled(1500) }

    func scaled(_ value:CGFloat) -> CGFloat {
        (value * scale * 2).rounded() / 2
    }
}

private struct PlannerLayoutMetricsKey:EnvironmentKey {
    static let defaultValue = PlannerLayoutMetrics(viewport:PlannerLayoutMetrics.minimumViewport)
}

extension EnvironmentValues {
    var plannerLayout:PlannerLayoutMetrics {
        get { self[PlannerLayoutMetricsKey.self] }
        set { self[PlannerLayoutMetricsKey.self] = newValue }
    }
}

private struct PlannerFontModifier:ViewModifier {
    @Environment(\.plannerLayout) private var layout
    @ScaledMetric private var size:CGFloat
    let weight:Font.Weight
    let design:Font.Design

    init(size:CGFloat,weight:Font.Weight,design:Font.Design) {
        _size = ScaledMetric(
            wrappedValue:size,
            relativeTo:Self.relativeTextStyle(for:size)
        )
        self.weight = weight
        self.design = design
    }

    func body(content:Content) -> some View {
        content.font(.system(size:layout.scaled(size),weight:weight,design:design))
    }

    /// Keeps the existing visual hierarchy while allowing the system text-size
    /// preference to scale every custom Planner font consistently.
    private static func relativeTextStyle(for size:CGFloat) -> Font.TextStyle {
        switch size {
        case 30...:return .largeTitle
        case 22...:return .title
        case 18...:return .title3
        case 14...:return .headline
        case 12...:return .body
        case 10...:return .footnote
        default:return .caption2
        }
    }
}

extension View {
    func plannerFont(size:CGFloat,weight:Font.Weight = .regular,design:Font.Design = .default) -> some View {
        modifier(PlannerFontModifier(size:size,weight:weight,design:design))
    }

    func plannerPageLayout(_ layout:PlannerLayoutMetrics) -> some View {
        padding(.horizontal,layout.pageHorizontalInset)
            .padding(.vertical,layout.pageVerticalInset)
            .frame(maxWidth:layout.pageContentMaximum)
            .frame(maxWidth:.infinity)
    }
}

enum PlannerTheme {
    static let blue = Color(red:0.025,green:0.45,blue:0.97)
    static func project(_ project:PlannerProject) -> Color {
        switch project.accent {
        case .automatic:return self.project(project.name)
        case .blue:return .blue
        case .purple:return .purple
        case .teal:return .teal
        case .green:return .green
        case .orange:return .orange
        case .indigo:return .indigo
        case .red:return .red
        }
    }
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
    @Environment(\.plannerLayout) private var layout
    let padding:CGFloat
    let content:Content
    init(padding:CGFloat = 22,@ViewBuilder content:()->Content) { self.padding = padding; self.content = content() }
    var body:some View {
        content.padding(layout.scaled(padding)).frame(maxWidth:.infinity,alignment:.leading)
            .background(scheme == .dark ? Color(red:0.115,green:0.12,blue:0.14) : Color.white)
            .clipShape(RoundedRectangle(cornerRadius:layout.scaled(21),style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(21),style:.continuous).strokeBorder(Color.primary.opacity(scheme == .dark ? 0.08 : 0.055)))
            .shadow(color:.black.opacity(scheme == .dark ? 0 : 0.025),radius:layout.scaled(10),x:0,y:layout.scaled(4))
    }
}

struct PlannerPageHeader<Trailing:View>:View {
    @Environment(\.plannerLayout) private var layout
    let kicker:String
    let title:String
    let subtitle:String
    let trailing:Trailing

    init(kicker:String,title:String,subtitle:String,@ViewBuilder trailing:()->Trailing) {
        self.kicker = kicker
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body:some View {
        ViewThatFits(in:.horizontal) {
            HStack(alignment:.center,spacing:layout.pageSectionSpacing) {
                copy
                Spacer(minLength:layout.pageSectionSpacing)
                trailing
            }
            VStack(alignment:.leading,spacing:layout.scaled(14)) {
                copy
                trailing
            }
        }
    }

    private var copy:some View {
        VStack(alignment:.leading,spacing:layout.scaled(9)) {
            Text(kicker.uppercased())
                .plannerFont(size:10,weight:.semibold).tracking(layout.scaled(0.7))
                .foregroundStyle(.secondary).lineLimit(1)
            Text(title)
                .plannerFont(size:34,weight:.semibold).tracking(-layout.scaled(1))
                .lineLimit(2).accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .plannerFont(size:12).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true)
        }
    }
}
struct IconTile:View {
    @Environment(\.plannerLayout) private var layout
    var symbol:String; var tint:Color = .blue; var size:CGFloat = 28
    var body:some View {
        let scaledSize = layout.scaled(size)
        Image(systemName:symbol).font(.system(size:scaledSize*0.48,weight:.medium))
            .foregroundStyle(tint).frame(width:scaledSize,height:scaledSize)
            .background(tint.opacity(0.11),in:RoundedRectangle(cornerRadius:scaledSize*0.30,style:.continuous))
            .accessibilityHidden(true)
    }
}
struct PlannerPrimaryStyle:ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.plannerLayout) private var layout
    func makeBody(configuration:Configuration) -> some View {
        configuration.label.plannerActionButtonLayout(layout)
            .foregroundStyle(isEnabled ? Color.white : Color.secondary)
            .background(isEnabled ? PlannerTheme.blue.opacity(configuration.isPressed ? 0.75 : 1) : Color.secondary.opacity(0.16),
                        in:RoundedRectangle(cornerRadius:layout.scaled(11),style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(11),style:.continuous)
                .strokeBorder(Color.primary.opacity(isEnabled ? 0 : 0.08)))
    }
}

struct PlannerSecondaryStyle:ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.plannerLayout) private var layout

    func makeBody(configuration:Configuration) -> some View {
        configuration.label.plannerActionButtonLayout(layout)
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .background(backgroundColor(isPressed:configuration.isPressed),
                        in:RoundedRectangle(cornerRadius:layout.scaled(11),style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(11),style:.continuous)
                .strokeBorder(Color.primary.opacity(isEnabled ? (colorScheme == .dark ? 0.20 : 0.13) : 0.08)))
    }

    private func backgroundColor(isPressed:Bool) -> Color {
        guard isEnabled else { return Color.secondary.opacity(0.09) }
        if colorScheme == .dark {
            return Color.white.opacity(isPressed ? 0.11 : 0.055)
        }
        return Color.white.opacity(isPressed ? 0.72 : 1)
    }
}

private extension View {
    func plannerActionButtonLayout(_ layout:PlannerLayoutMetrics) -> some View {
        plannerFont(size:13,weight:.semibold)
            .padding(.horizontal,layout.scaled(17))
            .padding(.vertical,layout.scaled(12))
            .fixedSize(horizontal:false,vertical:true)
    }
}
struct MetadataBadge:View {
    @Environment(\.plannerLayout) private var layout
    var text:String; var color:Color = .secondary; var accessibilityText:String? = nil
    var body:some View {
        Text(text).plannerFont(size:11,weight:.medium).lineLimit(2)
            .fixedSize(horizontal:false,vertical:true)
            .padding(.horizontal,layout.scaled(8)).padding(.vertical,layout.scaled(5)).foregroundStyle(color)
            .background(color.opacity(0.09),in:RoundedRectangle(cornerRadius:layout.scaled(6),style:.continuous))
            .accessibilityLabel(accessibilityText ?? text)
    }
}
struct EmptyState:View {
    @Environment(\.plannerLayout) private var layout
    var symbol:String; var title:String; var text:String
    var body:some View {
        VStack(spacing:layout.scaled(13)) {
            Image(systemName:symbol).plannerFont(size:33,weight:.light).foregroundStyle(PlannerTheme.blue)
                .frame(width:layout.scaled(66),height:layout.scaled(66)).background(PlannerTheme.blue.opacity(0.075),in:RoundedRectangle(cornerRadius:layout.scaled(21)))
                .accessibilityHidden(true)
            Text(title).plannerFont(size:18,weight:.semibold)
                .accessibilityAddTraits(.isHeader)
            Text(text).plannerFont(size:12).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                .multilineTextAlignment(.center).frame(maxWidth:layout.scaled(340))
        }.padding(.vertical,layout.scaled(40)).frame(maxWidth:.infinity)
    }
}
struct FieldCaption<Content:View>:View {
    @Environment(\.plannerLayout) private var layout
    let title:String; let content:Content
    init(_ title:String,@ViewBuilder content:()->Content) { self.title = title; self.content = content() }
    var body:some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Text(title).plannerFont(size:12).foregroundStyle(.secondary)
            content
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

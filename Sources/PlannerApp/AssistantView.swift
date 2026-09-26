import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct AssistantView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    @ScaledMetric(relativeTo:.body) private var composerHeightScale:CGFloat = 1
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            PlannerPageHeader(
                kicker:"Подумаем вместе",
                title:"Личный помощник",
                subtitle:"От мыслей — к понятным шагам."
            ) {
                Label("Qwen3 · 4B",systemImage:"sparkles").plannerFont(size:11,weight:.medium).foregroundStyle(.purple)
                    .padding(.horizontal,layout.scaled(12)).padding(.vertical,layout.scaled(9)).background(Color.purple.opacity(0.08),in:Capsule())
            }
            .padding(.bottom,layout.pageSectionSpacing)
            VStack(alignment:.leading,spacing:0) {
                Label("Модель предлагает, ты решаешь. Черновики становятся задачами только после подтверждения.",systemImage:"checkmark.shield")
                    .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
                    .padding(layout.scaled(13)).frame(maxWidth:.infinity,alignment:.leading)
                    .background(Color.primary.opacity(0.03),in:RoundedRectangle(cornerRadius:layout.scaled(11))).padding(.bottom,layout.scaled(12))
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:layout.scaled(22)) {
                            if model.messages.isEmpty {
                                EmptyState(symbol:"sparkles",title:"С чего начнём?",text:"Расскажи о цели и времени, которым располагаешь. Помощник предложит шаги — без автоматического добавления.")
                                ViewThatFits(in:.horizontal) {
                                    HStack(spacing:layout.scaled(10)) { starters }
                                    VStack(spacing:layout.scaled(10)) { starters }
                                }.frame(maxWidth:.infinity).padding(.bottom,layout.scaled(25))
                            }
                            ForEach(model.messages) { message in ChatMessageView(message:message) }
                            if model.isChatBusy {
                                HStack(spacing:layout.scaled(12)) {
                                    ProgressView().controlSize(layout.scale >= 1.15 ? .large : .regular)
                                    VStack(alignment:.leading,spacing:layout.scaled(4)) {
                                        Text("Готовит предложение…").plannerFont(size:12,weight:.medium)
                                        Text("Задачи пока не добавлены.").plannerFont(size:10).foregroundStyle(.secondary)
                                    }
                                }.padding(layout.scaled(14))
                                    .accessibilityElement(children:.combine)
                                    .accessibilityLabel("Помощник готовит предложение. Задачи пока не добавлены")
                            }
                            Color.clear.frame(height:1).id("chat-bottom")
                        }.padding(.vertical,layout.scaled(12)).padding(.horizontal,layout.scaled(2))
                    }
                    .onChange(of:model.messages.count) { _ in proxy.scrollTo("chat-bottom",anchor:.bottom) }
                    .onChange(of:model.isChatBusy) { _ in proxy.scrollTo("chat-bottom",anchor:.bottom) }
                    .onAppear { proxy.scrollTo("chat-bottom",anchor:.bottom) }
                }
                composer.padding(.top,layout.scaled(12))
                Text("Помощник видит последние 6 сообщений и до 30 активных задач. Чаты ChatGPT, папки и календари не подключены.")
                    .plannerFont(size:10).foregroundStyle(.tertiary).lineSpacing(layout.scaled(3)).padding(.top,layout.scaled(10))
            }
            .frame(maxWidth:layout.scaled(1160),maxHeight:.infinity,alignment:.leading)
        }.plannerPageLayout(layout)
    }
    @ViewBuilder private var starters:some View {
        starter("Задачи по MindFlow",text:"Предложи две задачи для проверки звука в MindFlow. Есть 60 минут: по 30 минут на каждую. Без выдуманных сроков.")
        starter("Подготовиться к занятиям",text:"Помоги сформулировать одну задачу по подготовке к занятиям. У меня есть 40 минут. Не задавай срок, если я его не указал.")
    }
    private func starter(_ title:String,text:String) -> some View {
        Button(title) { model.composer = text }.buttonStyle(.bordered)
            .controlSize(layout.scale >= 1.1 ? .regular : .small)
    }
    private var composer:some View {
        PlannerCard(padding:14) {
            VStack(spacing:layout.scaled(10)) {
                TextEditor(text:$model.composer).plannerFont(size:13).scrollContentBackground(.hidden)
                    .frame(height:layout.scaled(80)*composerHeightScale)
                    .accessibilityLabel("Сообщение помощнику")
                    .accessibilityHint("Введи запрос. Команда плюс Return отправляет сообщение")
                    .overlay(alignment:.topLeading) {
                        if model.composer.isEmpty {
                            Text("Например: есть два часа. Нужно подготовиться к занятиям и проверить звук в MindFlow.")
                                .plannerFont(size:13).foregroundStyle(.tertiary).padding(.top,layout.scaled(1)).padding(.leading,layout.scaled(5)).allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                Divider()
                HStack {
                    Text(model.isChatBusy ? "Запрос обрабатывается локально" : "⌘ ↩ — отправить · Enter — новая строка")
                        .plannerFont(size:10).foregroundStyle(.secondary)
                    Spacer()
                    if model.isChatBusy {
                        Button("Остановить") { model.cancelGeneration() }.buttonStyle(.bordered)
                    } else {
                        Button { model.sendMessage() } label: { Label("Предложить шаги",systemImage:"arrow.up") }
                            .buttonStyle(PlannerPrimaryStyle()).keyboardShortcut(.return,modifiers:.command)
                            .disabled(model.composer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}

@MainActor struct ChatMessageView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    var message:ChatMessage
    private var isUser:Bool { message.role == "user" }
    var body:some View {
        HStack(alignment:.top) {
            if isUser { Spacer(minLength:layout.scaled(70)) }
            VStack(alignment:.leading,spacing:layout.scaled(11)) {
                HStack(spacing:layout.scaled(8)) {
                    if !isUser {
                        Image(systemName:message.role == "notice" ? "info.circle" : "sparkles")
                            .plannerFont(size:13).foregroundStyle(message.role == "notice" ? Color.orange : .purple)
                            .accessibilityHidden(true)
                    }
                    Text(isUser ? "Ты" : message.role == "notice" ? "Сообщение приложения" : "Помощник")
                        .plannerFont(size:11,weight:.semibold)
                    if let date = PlannerClock.timestampDate(message.created_at) {
                        Text(PlannerTheme.dateLabel(date,format:"HH:mm")).plannerFont(size:10).foregroundStyle(.tertiary)
                    }
                }
                // Verbatim Text, not HTML or attributed Markdown from an untrusted model.
                Text(verbatim:message.content).plannerFont(size:13).lineSpacing(layout.scaled(5)).textSelection(.enabled)
                    .foregroundStyle(message.role == "notice" ? Color.orange : Color.primary)
                    .fixedSize(horizontal:false,vertical:true)
                if !message.drafts.isEmpty {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:layout.scaled(260)),spacing:layout.scaled(12))],alignment:.leading,spacing:layout.scaled(12)) {
                        ForEach(message.drafts) { draft in DraftCardView(draft:draft) }
                    }.padding(.top,layout.scaled(5))
                }
            }
            .padding(layout.scaled(isUser ? 16 : 7))
            .frame(maxWidth:isUser ? layout.scaled(600) : .infinity,alignment:.leading)
            .background(isUser ? PlannerTheme.blue.opacity(0.075) : Color.clear,in:RoundedRectangle(cornerRadius:layout.scaled(16),style:.continuous))
            if !isUser { Spacer(minLength:0) }
        }
        .accessibilityElement(children:.contain)
        .accessibilityLabel(messageAccessibilityLabel)
    }

    private var messageAccessibilityLabel:String {
        let author = isUser ? "Ты" : message.role == "notice" ? "Сообщение приложения" : "Помощник"
        guard let date = PlannerClock.timestampDate(message.created_at) else { return author }
        return "\(author), \(PlannerTheme.dateLabel(date,format:"HH:mm"))"
    }
}
@MainActor struct DraftCardView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    var draft:Draft
    var body:some View {
        PlannerCard(padding:16) {
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                Text(draft.task.title).plannerFont(size:13,weight:.semibold).fixedSize(horizontal:false,vertical:true)
                if !draft.task.result.isEmpty { Text(draft.task.result).plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(3)).textSelection(.enabled) }
                TaskBadgesView(input:draft.task)
                if draft.status == "pending" {
                    HStack(spacing:layout.scaled(12)) {
                        Button("Проверить и добавить") { model.review(draft) }.buttonStyle(.borderedProminent)
                            .controlSize(layout.scale >= 1.1 ? .regular : .small)
                        Button("Не добавлять") { model.discard(draft) }.buttonStyle(.plain).plannerFont(size:10).foregroundStyle(.secondary)
                    }
                } else {
                    Label(draft.status == "saved" ? "Добавлено в задачи" : "Черновик отклонён",systemImage:draft.status == "saved" ? "checkmark.circle" : "minus.circle")
                        .plannerFont(size:11).foregroundStyle(draft.status == "saved" ? Color.green : Color.secondary)
                }
            }
        }
        .opacity(draft.status == "pending" ? 1 : 0.65)
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Предложение задачи: \(draft.task.title)")
        .accessibilityValue(draftAccessibilityStatus)
    }

    private var draftAccessibilityStatus:String {
        switch draft.status {
        case "saved":return "Добавлено в задачи"
        case "discarded":return "Черновик отклонён"
        default:return "Ожидает решения"
        }
    }
}

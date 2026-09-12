import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct AssistantView:View {
    @EnvironmentObject private var model:AppModel
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                VStack(alignment:.leading,spacing:9) {
                    Text("Подумаем вместе").font(.system(size:11)).foregroundStyle(.secondary)
                    Text("Личный помощник").font(.system(size:32,weight:.bold)).tracking(-0.8)
                    Text("От мыслей — к понятным шагам.").font(.system(size:12)).foregroundStyle(.secondary)
                }
                Spacer()
                Label("Qwen3 · 4B",systemImage:"sparkles").font(.system(size:11,weight:.medium)).foregroundStyle(.purple)
                    .padding(.horizontal,12).padding(.vertical,9).background(Color.purple.opacity(0.08),in:Capsule())
            }.padding(.bottom,20)
            Label("Модель предлагает, ты решаешь. Черновики становятся задачами только после подтверждения.",systemImage:"checkmark.shield")
                .font(.system(size:11)).foregroundStyle(.secondary).lineSpacing(3)
                .padding(13).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.primary.opacity(0.03),in:RoundedRectangle(cornerRadius:11)).padding(.bottom,12)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:22) {
                        if model.messages.isEmpty {
                            EmptyState(symbol:"sparkles",title:"С чего начнём?",text:"Расскажи о цели и времени, которым располагаешь. Помощник предложит шаги — без автоматического добавления.")
                            HStack(spacing:10) {
                                starter("Задачи по MindFlow",text:"Предложи две задачи для проверки звука в MindFlow. Есть 60 минут: по 30 минут на каждую. Без выдуманных сроков.")
                                starter("Подготовиться к занятиям",text:"Помоги сформулировать одну задачу по подготовке к занятиям. У меня есть 40 минут. Не задавай срок, если я его не указал.")
                            }.frame(maxWidth:.infinity).padding(.bottom,25)
                        }
                        ForEach(model.messages) { message in ChatMessageView(message:message) }
                        if model.isChatBusy {
                            HStack(spacing:12) {
                                ProgressView().controlSize(.small)
                                VStack(alignment:.leading,spacing:4) {
                                    Text("Готовит предложение…").font(.system(size:12,weight:.medium))
                                    Text("Задачи пока не добавлены.").font(.system(size:10)).foregroundStyle(.secondary)
                                }
                            }.padding(14)
                        }
                        Color.clear.frame(height:1).id("chat-bottom")
                    }.padding(.vertical,12).padding(.horizontal,2)
                }
                .onChange(of:model.messages.count) { _ in proxy.scrollTo("chat-bottom",anchor:.bottom) }
                .onChange(of:model.isChatBusy) { _ in proxy.scrollTo("chat-bottom",anchor:.bottom) }
                .onAppear { proxy.scrollTo("chat-bottom",anchor:.bottom) }
            }
            composer.padding(.top,12)
            Text("Помощник видит последние 6 сообщений и до 30 активных задач. Чаты ChatGPT, папки и календари не подключены.")
                .font(.system(size:10)).foregroundStyle(.tertiary).lineSpacing(3).padding(.top,10)
        }.padding(28).frame(maxWidth:1160).frame(maxWidth:.infinity)
    }
    private func starter(_ title:String,text:String) -> some View {
        Button(title) { model.composer = text }.buttonStyle(.bordered).controlSize(.small)
    }
    private var composer:some View {
        PlannerCard(padding:14) {
            VStack(spacing:10) {
                TextEditor(text:$model.composer).font(.system(size:13)).scrollContentBackground(.hidden)
                    .frame(height:80).accessibilityLabel("Сообщение помощнику")
                    .overlay(alignment:.topLeading) {
                        if model.composer.isEmpty {
                            Text("Например: есть два часа. Нужно подготовиться к занятиям и проверить звук в MindFlow.")
                                .font(.system(size:13)).foregroundStyle(.tertiary).padding(.top,1).padding(.leading,5).allowsHitTesting(false)
                        }
                    }
                Divider()
                HStack {
                    Text(model.isChatBusy ? "Запрос обрабатывается локально" : "⌘ ↩ — отправить · Enter — новая строка")
                        .font(.system(size:10)).foregroundStyle(.secondary)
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
    var message:ChatMessage
    private var isUser:Bool { message.role == "user" }
    var body:some View {
        HStack(alignment:.top) {
            if isUser { Spacer(minLength:70) }
            VStack(alignment:.leading,spacing:11) {
                HStack(spacing:8) {
                    if !isUser { Image(systemName:message.role == "notice" ? "info.circle" : "sparkles").foregroundStyle(message.role == "notice" ? Color.orange : .purple) }
                    Text(isUser ? "Ты" : message.role == "notice" ? "Сообщение приложения" : "Помощник")
                        .font(.system(size:11,weight:.semibold))
                    if let date = PlannerClock.timestampDate(message.created_at) {
                        Text(PlannerTheme.dateLabel(date,format:"HH:mm")).font(.system(size:10)).foregroundStyle(.tertiary)
                    }
                }
                // Verbatim Text, not HTML or attributed Markdown from an untrusted model.
                Text(verbatim:message.content).font(.system(size:13)).lineSpacing(5).textSelection(.enabled)
                    .foregroundStyle(message.role == "notice" ? Color.orange : Color.primary)
                    .fixedSize(horizontal:false,vertical:true)
                if !message.drafts.isEmpty {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:260),spacing:12)],alignment:.leading,spacing:12) {
                        ForEach(message.drafts) { draft in DraftCardView(draft:draft) }
                    }.padding(.top,5)
                }
            }
            .padding(isUser ? 16 : 7)
            .frame(maxWidth:isUser ? 600 : .infinity,alignment:.leading)
            .background(isUser ? PlannerTheme.blue.opacity(0.075) : Color.clear,in:RoundedRectangle(cornerRadius:16,style:.continuous))
            if !isUser { Spacer(minLength:0) }
        }
    }
}
@MainActor struct DraftCardView:View {
    @EnvironmentObject private var model:AppModel
    var draft:Draft
    var body:some View {
        PlannerCard(padding:16) {
            VStack(alignment:.leading,spacing:12) {
                Text(draft.task.title).font(.system(size:13,weight:.semibold)).fixedSize(horizontal:false,vertical:true)
                if !draft.task.result.isEmpty { Text(draft.task.result).font(.system(size:11)).foregroundStyle(.secondary).lineSpacing(3).textSelection(.enabled) }
                TaskBadgesView(input:draft.task)
                if draft.status == "pending" {
                    HStack(spacing:12) {
                        Button("Проверить и добавить") { model.review(draft) }.buttonStyle(.borderedProminent).controlSize(.small)
                        Button("Не добавлять") { model.discard(draft) }.buttonStyle(.plain).font(.system(size:10)).foregroundStyle(.secondary)
                    }
                } else {
                    Label(draft.status == "saved" ? "Добавлено в задачи" : "Черновик отклонён",systemImage:draft.status == "saved" ? "checkmark.circle" : "minus.circle")
                        .font(.system(size:11)).foregroundStyle(draft.status == "saved" ? Color.green : Color.secondary)
                }
            }
        }.opacity(draft.status == "pending" ? 1 : 0.65)
    }
}

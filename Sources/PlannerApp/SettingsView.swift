import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct SettingsView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("reduceTransparency") private var reduceTransparency = false
    @AppStorage("reduceMotion") private var reduceMotion = false
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                VStack(alignment:.leading,spacing:layout.scaled(6)) {
                    Text("Твоё пространство").plannerFont(size:23,weight:.semibold)
                    Text("Планировщик Андрея · Native 0.5.0").plannerFont(size:11).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.cancelAction)
                    .controlSize(layout.controlSize)
            }.padding(layout.scaled(24))
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:layout.scaled(20)) {
                    PlannerCard {
                        VStack(alignment:.leading,spacing:layout.scaled(16)) {
                            Label("Оформление",systemImage:"paintbrush").plannerFont(size:14,weight:.semibold)
                            Picker("Тема",selection:$appearance) {
                                Text("Как в системе").tag("system"); Text("Светлая").tag("light"); Text("Тёмная").tag("dark")
                            }.pickerStyle(.segmented)
                            Toggle("Уменьшить прозрачность",isOn:$reduceTransparency)
                            Toggle("Уменьшить движение",isOn:$reduceMotion)
                        }.plannerFont(size:12).controlSize(layout.controlSize)
                    }
                    PlannerCard {
                        VStack(alignment:.leading,spacing:layout.scaled(13)) {
                            Label("Локальный помощник",systemImage:"sparkles").plannerFont(size:14,weight:.semibold)
                            Text("Qwen3 · 4B через Ollama").plannerFont(size:12,weight:.medium)
                            Text(model.health.message).plannerFont(size:11).foregroundStyle(model.health.ready ? Color.green : Color.secondary).textSelection(.enabled)
                            Text("Адрес: 127.0.0.1:11434. Без облачного запасного сервиса. Задачи и расчёт расписания работают без ИИ.")
                                .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                            ViewThatFits(in:.horizontal) {
                                HStack(spacing:layout.scaled(8)) { assistantButtons }
                                VStack(alignment:.leading,spacing:layout.scaled(8)) { assistantButtons }
                            }.controlSize(layout.controlSize)
                            Text("Если модели нет: ollama pull qwen3:4b").plannerFont(size:11,design:.monospaced).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    PlannerCard {
                        VStack(alignment:.leading,spacing:layout.scaled(13)) {
                            Label("Твои данные",systemImage:"externaldrive").plannerFont(size:14,weight:.semibold)
                            if PlannerLaunchConfiguration.validatedQADatabaseURL(model.databaseURL.path) != nil {
                                Label("Тестовая база",systemImage:"testtube.2")
                                    .plannerFont(size:12,weight:.semibold).foregroundStyle(.orange)
                            }
                            Text(model.databaseURL.path).plannerFont(size:11,design:.monospaced).foregroundStyle(.secondary).textSelection(.enabled)
                            if let backup = model.backupPath {
                                Text("Перед первым открытием создана резервная копия:\n\(backup)").plannerFont(size:11).foregroundStyle(.green).textSelection(.enabled)
                            }
                            ViewThatFits(in:.horizontal) {
                                HStack(spacing:layout.scaled(8)) { dataButtons }
                                VStack(alignment:.leading,spacing:layout.scaled(8)) { dataButtons }
                            }.controlSize(layout.scale >= 1.1 ? .regular : .small)
                            Text("База и её копии содержат личные задачи, переписку и защищённые ссылки на материалы проектов. JSON содержит только безопасные метаданные материалов. Ни JSON, ни копия базы не включают сами исходные файлы. Новые файлы экспорта и копий создаются с правами 0600 и не перезаписывают существующий файл. Приложение не шифрует данные; JSON-импорт не реализован.")
                                .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                        }
                    }
                    Text("Это локальный планировщик, не круглосуточный агент. Внешние чаты, календари и облачные хранилища пока не подключены. Материалы проектов остаются в выбранных тобой папках и не копируются внутрь приложения. Автозапуска и фоновой службы нет. Закрытие последнего окна завершает приложение.")
                        .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                }.padding(layout.scaled(22))
            }
        }.frame(width:layout.scaled(650),height:layout.scaled(640))
            .background(WorkspaceBackground())
    }
    @ViewBuilder private var assistantButtons:some View {
        Button(model.checkingHealth ? "Проверяю…" : "Проверить связь") { Task { await model.checkHealth() } }.disabled(model.checkingHealth)
        Button("Открыть Ollama") { model.openOllama() }
    }
    @ViewBuilder private var dataButtons:some View {
        Button("Показать в Finder") { model.revealData() }
        Button("Экспорт JSON…") { model.exportData() }.disabled(model.store == nil || model.isOpeningStore)
        Button("Копия базы…") { model.backupData() }.disabled(model.store == nil || model.isOpeningStore)
    }
}

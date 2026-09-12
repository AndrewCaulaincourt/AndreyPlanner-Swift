import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct SettingsView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("reduceTransparency") private var reduceTransparency = false
    @AppStorage("reduceMotion") private var reduceMotion = false
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                VStack(alignment:.leading,spacing:6) {
                    Text("Твоё пространство").font(.system(size:23,weight:.semibold))
                    Text("Планировщик Андрея · Native 0.4.1").font(.system(size:11)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(24)
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:20) {
                    PlannerCard {
                        VStack(alignment:.leading,spacing:16) {
                            Label("Оформление",systemImage:"paintbrush").font(.system(size:14,weight:.semibold))
                            Picker("Тема",selection:$appearance) {
                                Text("Как в системе").tag("system"); Text("Светлая").tag("light"); Text("Тёмная").tag("dark")
                            }.pickerStyle(.segmented)
                            Toggle("Уменьшить прозрачность",isOn:$reduceTransparency)
                            Toggle("Уменьшить движение",isOn:$reduceMotion)
                        }.font(.system(size:12))
                    }
                    PlannerCard {
                        VStack(alignment:.leading,spacing:13) {
                            Label("Локальный помощник",systemImage:"sparkles").font(.system(size:14,weight:.semibold))
                            Text("Qwen3 · 4B через Ollama").font(.system(size:12,weight:.medium))
                            Text(model.health.message).font(.system(size:11)).foregroundStyle(model.health.ready ? Color.green : Color.secondary).textSelection(.enabled)
                            Text("Адрес: 127.0.0.1:11434. Без облачного запасного сервиса. Задачи и расчёт расписания работают без ИИ.")
                                .font(.system(size:11)).foregroundStyle(.secondary).lineSpacing(4)
                            HStack {
                                Button(model.checkingHealth ? "Проверяю…" : "Проверить связь") { Task { await model.checkHealth() } }.disabled(model.checkingHealth)
                                Button("Открыть Ollama") { model.openOllama() }
                            }
                            Text("Если модели нет: ollama pull qwen3:4b").font(.system(size:11,design:.monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    PlannerCard {
                        VStack(alignment:.leading,spacing:13) {
                            Label("Твои данные",systemImage:"externaldrive").font(.system(size:14,weight:.semibold))
                            if PlannerLaunchConfiguration.validatedQADatabaseURL(model.databaseURL.path) != nil {
                                Label("Тестовая база",systemImage:"testtube.2")
                                    .font(.system(size:12,weight:.semibold)).foregroundStyle(.orange)
                            }
                            Text(model.databaseURL.path).font(.system(size:11,design:.monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                            if let backup = model.backupPath {
                                Text("Перед первым открытием создана резервная копия:\n\(backup)").font(.system(size:11)).foregroundStyle(.green).textSelection(.enabled)
                            }
                            HStack {
                                Button("Показать в Finder") { model.revealData() }
                                Button("Экспорт JSON…") { model.exportData() }.disabled(model.store == nil || model.isOpeningStore)
                                Button("Копия базы…") { model.backupData() }.disabled(model.store == nil || model.isOpeningStore)
                            }.controlSize(.small)
                            Text("База, экспорт и копии содержат личные задачи и переписку. Новые файлы экспорта и копий создаются с правами 0600 и не перезаписывают существующий файл. Приложение не шифрует данные; JSON-импорт не реализован.")
                                .font(.system(size:11)).foregroundStyle(.secondary).lineSpacing(4)
                        }
                    }
                    Text("Это локальный планировщик, не круглосуточный агент. Внешние чаты, календари и папки проектов пока не подключены. Автозапуска и фоновой службы нет. Закрытие последнего окна завершает приложение.")
                        .font(.system(size:11)).foregroundStyle(.secondary).lineSpacing(4)
                }.padding(22)
            }
        }.frame(width:650,height:640)
            .background(WorkspaceBackground())
    }
}

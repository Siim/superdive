import SuperdiveCore
import SwiftUI

/// Settings › Later: the schedules, what is watched now, and "Open at login".
struct LaterSettingsSection: View {
    let later: LaterCenter

    var body: some View {
        Section {
            if later.isElsewhere {
                Label(HUDCopy.otherCopy, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else if later.book.schedules.isEmpty {
                Text("Nothing is scheduled. Say or type “every weekday at 9 open Calendar”.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(later.book.schedules) { schedule in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Toggle(isOn: Binding(get: { schedule.isOn }, set: { later.setOn($0, schedule) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(schedule.request)
                            Text(later.line(for: schedule)).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Button(role: .destructive) { later.remove(schedule) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .help("Delete schedule")
                        .accessibilityLabel("Delete \(schedule.request)")
                }
            }
            ForEach(later.book.watches) { watch in
                LabeledContent {
                    Button("Stop") { later.stop(watch) }.accessibilityLabel("Stop watching \(watch.condition)")
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(watch.condition)
                        Text(later.line(for: watch)).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Picker("Stop watching after", selection: Binding(get: { later.book.watchHours }, set: { later.setWatchHours($0) })) {
                ForEach(LaterBook.watchHourChoices, id: \.self) { Text($0 == 1 ? "1 hour" : "\($0) hours").tag($0) }
            }
            .disabled(later.isElsewhere)
            Toggle("Open at login", isOn: Binding(get: { later.loginState == .on }, set: { later.setLogin($0) }))
                .disabled(later.loginState == .unavailable)
            if later.loginState == .needsApproval {
                Text("Allow Superdive in System Settings › General › Login Items.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(Array(later.book.records.prefix(3).enumerated()), id: \.offset) { _, record in
                LabeledContent {
                    Text(record.at, format: .dateTime.weekday().hour().minute()).monospacedDigit()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.title)
                        Text(record.text).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
            }
            if !later.book.records.isEmpty || later.keepsUnreadable {
                Button("Clear results") { later.forgetResults() }
                    .help("Deletes what is kept about how the last ones went, and schedules Superdive couldn't read")
            }
        } header: {
            Text("Later")
        } footer: {
            Text(SettingsCopy.later)
        }
    }
}

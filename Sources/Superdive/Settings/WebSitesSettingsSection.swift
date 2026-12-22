import SuperdiveCore
import SwiftUI

/// Settings › Websites: the user's own sites, opened and searched by the names they give them.
struct WebSitesSettingsSection: View {
    @Binding var sites: [OwnSite]
    @State private var name = ""
    @State private var address = ""
    @State private var problem: String?

    var body: some View {
        Section {
            ForEach(sites, id: \.name) { site in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(site.name)
                        Text(site.address)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(site.address)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button(role: .destructive) {
                        sites.removeAll { $0 == site }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this site")
                    .accessibilityLabel("Remove \(site.name)")
                }
            }
            TextField("Name", text: $name, prompt: Text("wiki"))
                .onSubmit(add)
                .unsaved(name, address)
            TextField("Address", text: $address, prompt: Text("https://wiki.example.com/search?q={}"))
                .autocorrectionDisabled()
                .onSubmit(add)
            HStack(alignment: .firstTextBaseline) {
                if let problem {
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Add site", action: add)
                    .disabled(name.isEmpty || address.isEmpty)
            }
        } header: {
            Text("Websites")
        } footer: {
            Text("Say “open wiki” to open a site you added, and “search wiki for holidays” to search it. Put {} in the address where the search words go. YouTube, Google, Wikipedia, Delfi and other well-known sites work without adding them; a site you add with the same name is used instead. An installed app with the name opens first.")
        }
        .onChange(of: name) { problem = nil }
        .onChange(of: address) { problem = nil }
    }

    private func add() {
        guard !name.isEmpty, !address.isEmpty else { return }
        problem = OwnSite.problem(name: name, address: address, among: sites)
        guard problem == nil else { return }
        sites.append(OwnSite(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                             address: address.trimmingCharacters(in: .whitespacesAndNewlines)))
        name = ""
        address = ""
    }
}

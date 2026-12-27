import SwiftUI

struct ScriptManagerView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    @State private var editing: UserScript?

    var body: some View {
        NavigationStack {
            List {
                if store.scripts.isEmpty {
                    Text("还没有脚本。点右上角 + 粘贴油猴脚本（带 ==UserScript== 头），保存后刷新页面生效。")
                        .foregroundStyle(.secondary)
                }
                ForEach(store.scripts) { s in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.name).lineLimit(1)
                            Text(s.matches.isEmpty ? "*://*/*" : s.matches.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { s.enabled },
                            set: { v in var c = s; c.enabled = v; store.upsertScript(c) }
                        )).labelsHidden()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { editing = s }
                }
                .onDelete { idx in
                    idx.map { store.scripts[$0].id }.forEach { store.deleteScript($0) }
                }
            }
            .navigationTitle("油猴脚本")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { editing = UserScript(code: Self.template) } label: { Image(systemName: "plus") }
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .sheet(item: $editing) { s in
                ScriptEditorView(script: s).environmentObject(store)
            }
        }
    }

    static let template = """
    // ==UserScript==
    // @name        示例脚本
    // @match       *://*/*
    // @run-at      document-end
    // ==/UserScript==
    (function() {
      'use strict';
      GM_addStyle('body { }');
      console.log('hello from userscript');
    })();
    """
}

struct ScriptEditorView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    @State var script: UserScript

    var body: some View {
        NavigationStack {
            TextEditor(text: $script.code)
                .font(.system(.footnote, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(8)
                .navigationTitle(script.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            store.upsertScript(script)
                            store.reload()
                            dismiss()
                        }
                    }
                }
        }
    }
}

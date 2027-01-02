import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct ScriptManagerView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    @State private var editing: UserScript?
    @State private var importing = false
    @State private var importMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section("当前页") {
                    Text(store.currentPageURLString.isEmpty ? "起始页" : store.currentPageURLString)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Label("匹配 \(store.scriptsMatchingCurrentPage.count) 个，已注入 \(store.injectedScriptNames.count) 个",
                          systemImage: store.injectedScriptNames.isEmpty
                              ? "puzzlepiece.extension" : "checkmark.circle.fill")
                        .foregroundStyle(store.injectedScriptNames.isEmpty ? Color.secondary : Color.green)
                    if !store.injectedScriptNames.isEmpty {
                        Text(store.injectedScriptNames.joined(separator: "、"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let err = store.lastScriptError {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.red)
                    }
                }
                Section("验证注入") {
                    Toggle("脚本自检（打开任意网页右下角显示标记）", isOn: Binding(
                        get: { store.selfCheckScript?.enabled ?? false },
                        set: { store.setSelfCheck($0) }
                    ))
                    Text("开启后打开任意网页，看到绿色「乐邦脚本自检 ✓」说明注入链路通；看不到就是注入没通。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if store.scripts.isEmpty {
                    Text("还没有脚本。在 GreasyFork 等网站点「安装此脚本」会自动弹出安装确认；也可以点右上角 + 手动粘贴。")
                        .foregroundStyle(.secondary)
                }
                ForEach(store.scripts) { s in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.name).lineLimit(1)
                            Text(s.matches.isEmpty ? "*://*/*" : s.matches.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            HStack(spacing: 6) {
                                Text(store.scriptStatusText(s))
                                    .foregroundStyle(store.injectedScriptNames.contains(s.name)
                                        ? Color.green : Color.secondary)
                                Text(s.runAt); if s.noFrames { Text("@noframes") }
                                if !s.requires.isEmpty { Text("@require×\(s.requires.count)") }
                            }
                            .font(.caption2).foregroundStyle(.secondary)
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
                    Menu {
                        Button { editing = UserScript(code: Self.template) } label: {
                            Label("新建脚本", systemImage: "doc.badge.plus")
                        }
                        Button { importing = true } label: {
                            Label("从文件导入（.user.js / 插件 .zip）", systemImage: "folder")
                        }
                    } label: { Image(systemName: "plus") }
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            // fileImporter 的 [.item] 在 iOS 上仍把 .js 置灰选不了；
            // 改用 UIDocumentPicker + asCopy + .data，任何文件都能选，拿到的是副本
            .sheet(isPresented: $importing) {
                ScriptDocumentPicker { url in
                    importMessage = store.importScriptFile(url)
                }
                .ignoresSafeArea()
            }
            .alert("导入", isPresented: Binding(get: { importMessage != nil },
                                               set: { if !$0 { importMessage = nil } })) {
                Button("好") { importMessage = nil }
            } message: { Text(importMessage ?? "") }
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
                            store.upsertScript(script)   // 内部已刷新当前页
                            dismiss()
                        }
                    }
                }
        }
    }
}

/// 点 GreasyFork「安装此脚本」后弹出的安装确认页
struct ScriptInstallView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    let pending: PendingScriptInstall
    @State private var showCode = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(pending.name).font(.title3.bold())
                        if !pending.scriptDescription.isEmpty {
                            Text(pending.scriptDescription)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 12) {
                            if !pending.version.isEmpty {
                                Label(pending.version, systemImage: "tag")
                            }
                            if !pending.author.isEmpty {
                                Label(pending.author, systemImage: "person")
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        if pending.existingScriptID != nil {
                            Label("已安装过，点安装将更新到此版本", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section("作用范围") {
                    if pending.matches.isEmpty {
                        Text("*://*/*（所有网站）").font(.footnote.monospaced())
                    } else {
                        ForEach(pending.matches, id: \.self) { m in
                            Text(m).font(.footnote.monospaced()).lineLimit(2)
                        }
                    }
                }
                if !pending.grants.isEmpty {
                    Section("权限") {
                        ForEach(pending.grants, id: \.self) { g in
                            Text(g).font(.footnote.monospaced())
                        }
                    }
                }
                Section("来源") {
                    Text(pending.sourceURLString)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                Section {
                    Button(showCode ? "收起源码" : "查看源码") { showCode.toggle() }
                    if showCode {
                        Text(pending.code)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle(pending.existingScriptID != nil ? "更新脚本" : "安装脚本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { store.dismissPendingScript(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(pending.existingScriptID != nil ? "更新" : "安装") {
                        store.installPendingScript(); dismiss()
                    }
                    .bold()
                }
            }
        }
    }
}


/// 文档选择器：.data 保证 .js/.user.js/.txt/.zip 都可选，asCopy 复制到沙盒免权限问题
struct ScriptDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    @Environment(\.dismiss) var dismiss

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var types: [UTType] = [.data, .item, .text, .plainText, .zip]
        if let js = UTType(filenameExtension: "js") { types.append(js) }
        if let txt = UTType(filenameExtension: "txt") { types.append(txt) }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: ScriptDocumentPicker
        init(_ parent: ScriptDocumentPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { parent.onPick(url) }
            parent.dismiss()
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.dismiss()
        }
    }
}

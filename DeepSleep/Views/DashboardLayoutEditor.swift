//
//  DashboardLayoutEditor.swift
//  Deep Sleep
//
//  总览页的布局编辑弹窗：拖动或用上下箭头调整卡片顺序，开关控制显隐，
//  底部一键恢复默认布局。改动实时写回绑定的 DashboardLayout。
//

import SwiftUI

struct DashboardLayoutEditor: View {

    @Binding var layout: DashboardLayout
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                Text(L10n.t("自定义总览布局"))
                    .font(.title3.weight(.semibold))
                Spacer(minLength: DS.Space.sm)
                if layout.isDefault {
                    Tag(text: L10n.t("默认布局"), color: DS.Tone.idle)
                }
            }

            Text(L10n.t("拖动排序，或用上下箭头调整顺序；关闭开关可隐藏卡片。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            List {
                Section(L10n.t("显示中")) {
                    ForEach(layout.visibleCards, id: \.self) { card in
                        visibleRow(card)
                    }
                    .onMove { indices, destination in
                        layout = layout.movingVisible(fromOffsets: indices, toOffset: destination)
                    }
                }

                Section(L10n.t("已隐藏")) {
                    if layout.hiddenCards.isEmpty {
                        Text(L10n.t("没有隐藏的卡片。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(layout.hiddenCards, id: \.self) { card in
                            hiddenRow(card)
                        }
                    }
                }
            }
            .listStyle(.inset)

            HStack(spacing: DS.Space.sm) {
                Button(L10n.t("恢复默认布局")) {
                    layout = .default
                }
                .disabled(layout.isDefault)

                Spacer()

                Button(L10n.t("完成")) {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(DS.Space.xl)
        .frame(minWidth: 600, minHeight: 640)
    }

    // MARK: - 行

    private func visibleRow(_ card: DashboardCardKind) -> some View {
        let first = layout.visible.first == card.rawValue
        let last = layout.visible.last == card.rawValue
        return HStack(spacing: DS.Space.sm) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
                .help(L10n.t("拖动排序"))

            Image(systemName: card.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DS.Tone.info)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(card.title)
                    .font(.callout.weight(.medium))
                Text(card.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: DS.Space.sm)

            Button {
                layout = layout.movingVisible(card, by: -1)
            } label: {
                Image(systemName: "arrow.up")
            }
            .buttonStyle(.borderless)
            .disabled(first)
            .help(L10n.t("上移"))

            Button {
                layout = layout.movingVisible(card, by: 1)
            } label: {
                Image(systemName: "arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(last)
            .help(L10n.t("下移"))

            Toggle("", isOn: Binding(
                get: { layout.isVisible(card) },
                set: { isVisible in
                    layout = isVisible ? layout.showing(card) : layout.hiding(card)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .help(L10n.t("显示这张卡片"))
        }
        .padding(.vertical, DS.Space.xxs)
    }

    private func hiddenRow(_ card: DashboardCardKind) -> some View {
        HStack(spacing: DS.Space.sm) {
            Image(systemName: card.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(card.title)
                    .font(.callout.weight(.medium))
                Text(card.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: DS.Space.sm)

            Button(L10n.t("显示")) {
                layout = layout.showing(card)
            }
            .controlSize(.small)
        }
        .padding(.vertical, DS.Space.xxs)
    }
}

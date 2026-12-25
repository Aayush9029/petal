import RouterFeature
import Shared
import SwiftUI

struct RouterFlowChart<AddButton: View>: View {
    let nodes: [RouterFlowNode]
    let selection: RouterModel.Selection
    let routerCaption: String
    let isRouterOn: Bool
    let isFlowing: Bool
    let onRouter: () -> Void
    let onSelect: (RouterModel.Selection) -> Void
    let onRemove: (CleanupRoute.ID) -> Void
    @State private var isHoveringRouter = false
    @ViewBuilder let addButton: () -> AddButton

    var body: some View {
        SettingsGlassContainer { chart }
    }

    private var chart: some View {
        VStack(spacing: 0) {
            hubs
                .frame(height: RouterFlowLayout.headerHeight, alignment: .top)
            VStack(spacing: RouterFlowLayout.rowSpacing) {
                ForEach(0 ..< RouterFlowLayout.rows(slots: slotCount), id: \.self) { row in
                    HStack(spacing: 0) {
                        slot(row * 2)
                            .frame(maxWidth: .infinity)
                        Spacer()
                            .frame(width: RouterFlowLayout.spineGap)
                        slot(row * 2 + 1)
                            .frame(maxWidth: .infinity)
                    }
                    .frame(height: RouterFlowLayout.nodeHeight)
                }
            }
        }
        .frame(height: RouterFlowLayout.height(slots: slotCount))
        .background(alignment: .top) {
            RouterFlowConnectors(slotCount: slotCount, activeSlot: activeSlot, routeTint: activeTint, isFlowing: isFlowing)
        }
    }

    private var slotCount: Int {
        nodes.count + 1
    }

    private var activeSlot: Int? {
        nodes.firstIndex { $0.id == selection }
    }

    private var activeTint: Color {
        nodes.first { $0.id == selection }?.style.tint ?? .accentColor
    }

    @ViewBuilder
    private func slot(_ index: Int) -> some View {
        if index < nodes.count {
            let node = nodes[index]
            RouteNode(node: node, isSelected: node.id == selection) { onSelect(node.id) }
                .overlay { ContextMenuPassthrough() }
                .contextMenu {
                    if let route = node.id.route {
                        Button("Remove", systemImage: "trash", role: .destructive) { onRemove(route) }
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
        } else if index == nodes.count {
            addButton()
        } else {
            Color.clear
        }
    }

    private var hubs: some View {
        VStack(spacing: RouterFlowLayout.hubSpacing) {
            sourceNode
            routerNode
        }
    }

    private var sourceNode: some View {
        Image(systemName: "waveform")
            .font(.system(size: 16, weight: .bold))
            .foregroundStyle(isFlowing ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
            .frame(width: RouterFlowLayout.hubSize, height: RouterFlowLayout.hubSize)
            .settingsGlass(in: .circle, tint: isFlowing ? SettingsTab.recording.fill.opacity(0.85) : nil)
            .overlay(alignment: .leading) {
                caption("Voice")
                    .foregroundStyle(.secondary)
                    .offset(x: RouterFlowLayout.hubSize + 10)
            }
    }

    private var routerNode: some View {
        Button(action: onRouter) {
            Image(systemName: SettingsTab.router.symbol)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(isRouterOn ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .rotationEffect(.degrees(180))
                .frame(width: RouterFlowLayout.hubSize, height: RouterFlowLayout.hubSize)
                .contentShape(.rect(cornerRadius: 12))
                .settingsGlass(
                    in: .rect(cornerRadius: 12, style: .continuous),
                    tint: isRouterOn ? SettingsTab.router.fill.opacity(0.85) : nil,
                    interactive: true
                )
                .overlay(alignment: .leading) {
                    caption(routerCaption)
                        .foregroundStyle(isHoveringRouter ? .primary : .secondary)
                        .contentShape(.rect)
                        .offset(x: RouterFlowLayout.hubSize + 10)
                }
        }
        .buttonStyle(.plain)
        .onHover { isHoveringRouter = $0 }
        .animation(.easeOut(duration: 0.14), value: isHoveringRouter)
        .animation(.smooth(duration: 0.2), value: isRouterOn)
        .help(isRouterOn ? "Turn text cleanup off" : "Turn text cleanup on")
        .accessibilityLabel("Text cleanup")
        .accessibilityValue(routerCaption)
        .accessibilityAddTraits(.isToggle)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .fixedSize()
    }
}

#Preview {
    let ghostty = CleanupRoute.ID(UUID())
    RouterFlowChart(
        nodes: [
            RouterFlowNode(id: .route(ghostty), trigger: .app(MacApp(bundleID: "com.mitchellh.ghostty", name: "Ghostty")), style: .preset(.aiPrompt)),
            RouterFlowNode(id: .route(CleanupRoute.ID(UUID())), trigger: .app(MacApp(bundleID: "com.apple.dt.Xcode", name: "Xcode")), style: .custom),
            RouterFlowNode(id: .fallback, trigger: nil, style: .preset(.cleanUp)),
        ],
        selection: .route(ghostty),
        routerCaption: "Cloud Model",
        isRouterOn: true,
        isFlowing: true,
        onRouter: {},
        onSelect: { _ in },
        onRemove: { _ in }
    ) {
        RouteAddButton(isPresented: false) {}
    }
    .frame(width: 440)
    .padding()
}

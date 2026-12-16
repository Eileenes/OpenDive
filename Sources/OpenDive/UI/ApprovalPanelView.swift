// UI/ApprovalPanelView.swift
// 高危动作范围绑定审批浮窗：清晰展示目标应用、具体操作与风险规则，由用户明确拍板

import SwiftUI

struct ApprovalPanelView: View {
    let request: ApprovalRequest
    let onDecision: (ApprovalDecision) -> Void

    private var accentHex: String {
        request.riskLevel == "critical" ? "#EF4444" : "#F59E0B"
    }

    private var badgeText: String {
        request.riskLevel == "critical" ? "高危拦截 · CRITICAL" : "敏感操作确认 · HIGH"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled.trianglebadge.exclamationmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(Color(hex: accentHex))
                Text(badgeText)
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(Color(hex: accentHex))
                Spacer()
                Text("作用域绑定审批")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.55))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(request.riskReason)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 6) {
                        Text("目标应用")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.5))
                            .frame(width: 52, alignment: .leading)
                        Text(request.targetApp)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(Color(hex: "#67E8F9"))
                    }
                    HStack(alignment: .top, spacing: 6) {
                        Text("待办动作")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.5))
                            .frame(width: 52, alignment: .leading)
                        Text(request.actionSummary)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(.white.opacity(0.9))
                            .lineLimit(2)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.07)))
            }

            HStack(spacing: 10) {
                Button(action: { onDecision(.abortTask) }) {
                    Text("中止整个任务")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)

                Button(action: { onDecision(.denyStep) }) {
                    Text("跳过此步")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color(hex: "#FCD34D"))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: "#F59E0B").opacity(0.18)))
                }
                .buttonStyle(.plain)

                Spacer()

                Button(action: { onDecision(.approveOnce) }) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.system(size: 12))
                        Text("批准仅本次执行")
                            .font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: "#10B981")))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(width: 470)
        .background(
            VisualEffectBlurView(material: .hudWindow, blendingMode: .behindWindow)
                .overlay(Color(hex: "#0F172A").opacity(0.86))
        )
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color(hex: accentHex).opacity(0.75), lineWidth: 1.5)
        )
        .shadow(color: .black.opacity(0.55), radius: 24, y: 12)
    }
}

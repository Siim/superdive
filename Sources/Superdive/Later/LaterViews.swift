import SuperdiveCore
import SwiftUI

/// "Weekly report starts in 10 s", with Start now and Skip; or the offer to open Superdive at login.
struct LaterBannerView: View {
    let later: LaterCenter
    let banner: LaterBanner

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: banner.kind == .offersLogin ? "power" : "calendar.badge.clock")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HUDColor.accent)
                .accessibilityHidden(true)
            Text(banner.text)
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(HUDColor.foreground)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if banner.kind == .offersLogin {
                HUDPillButton(title: "Open at login") { later.setLogin(true) }
                HUDIconButton(systemName: "xmark", label: "Not now") { later.dismissLoginOffer() }
            } else {
                HUDPillButton(title: "Start now") { later.startNow() }
                HUDPillButton(title: "Skip", help: "Skip (Escape)") { later.skip() }
            }
        }
        .padding(.horizontal, HUDMetrics.padding)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .onAppear { Announcer.announce(banner.text) }
    }
}

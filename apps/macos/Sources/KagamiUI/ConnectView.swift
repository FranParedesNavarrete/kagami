import KagamiCore
import KagamiMedia
import SwiftUI

/// Desplazamiento lateral oscilante para el gesto de error.
private struct ShakeEffect: GeometryEffect {
	var animatableData: CGFloat

	func effectValue(size: CGSize) -> ProjectionTransform {
		ProjectionTransform(CGAffineTransform(translationX: 7 * sin(animatableData * .pi * 4), y: 0))
	}
}

private struct CodeCell: View {
	enum Look { case normal, error, busy }

	var character: Character?
	var isActive: Bool
	var look: Look
	var index: Int

	var body: some View {
		TimelineView(.animation(minimumInterval: 1 / 30, paused: look != .busy && !(isActive && character == nil))) { timeline in
			let time = timeline.date.timeIntervalSinceReferenceDate
			ZStack {
				RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Brand.surfaceRaised)
				RoundedRectangle(cornerRadius: 14, style: .continuous)
					.strokeBorder(borderColor, lineWidth: isActive || look != .normal ? 1.5 : 1)
				if let character {
					Text(String(character))
						.font(Brand.mono(40))
						.foregroundStyle(look == .error ? Brand.coral : Brand.silver)
				} else if isActive, look == .normal {
					// Cursor parpadeante en la celda activa.
					Capsule().fill(Brand.mint)
						.frame(width: 2, height: 34)
						.opacity(sin(time * 5) > -0.2 ? 1 : 0.1)
				}
			}
			.opacity(look == .busy ? 0.55 + 0.45 * (0.5 + 0.5 * sin(time * 4 - Double(index) * 0.7)) : 1)
			.shadow(color: isActive && look == .normal ? Brand.mint.opacity(0.28) : .clear, radius: 10)
		}
		.frame(width: 62, height: 78)
	}

	private var borderColor: Color {
		switch look {
		case .error: Brand.coral
		case .busy: Brand.mint.opacity(0.7)
		case .normal: isActive ? Brand.mint : Brand.line
		}
	}
}

struct ConnectView: View {
	var session: SenderSession
	var onClose: () -> Void
	var onOpenSettings: () -> Void

	@AppStorage(AppSettings.serverURLKey) private var serverURL = ""
	@State private var code = ""
	@State private var attempted = false
	@State private var errorDismissed = false
	@State private var shake: CGFloat = 0
	@FocusState private var focused: Bool

	private var serverMissing: Bool { serverURL.trimmingCharacters(in: .whitespaces).isEmpty }

	private var isConnecting: Bool {
		switch session.phase {
		case .connecting, .negotiating: attempted
		default: false
		}
	}

	private var errorMessage: String? {
		guard attempted, !errorDismissed else { return nil }
		switch session.phase {
		case .failed(let failure): return StatusText.message(for: failure)
		case .ended(.connectionLost): return StatusText.line(for: session.phase)
		default: return nil
		}
	}

	private var look: CodeCell.Look {
		if errorMessage != nil { return .error }
		return isConnecting ? .busy : .normal
	}

	var body: some View {
		VStack(spacing: 0) {
			KagamiMark()
				.frame(width: 52, height: 52)
				.shadow(color: Brand.mint.opacity(0.35), radius: 18, y: 6)
				.padding(.bottom, 18)

			Text("Connect to a screen")
				.font(Brand.display(22))
				.foregroundStyle(Brand.silver)
			Text("Type the 4-character code shown on your TV")
				.font(.system(size: 13, design: .rounded))
				.foregroundStyle(Brand.muted)
				.padding(.top, 6)

			codeField
				.padding(.top, 26)

			statusArea
				.frame(height: 40)
				.padding(.top, 14)
		}
		.padding(.horizontal, 32)
		.padding(.top, 44)
		.padding(.bottom, 22)
		.frame(width: 360)
		.background(background)
		.onAppear { focused = true }
		.onChange(of: session.phase) { _, phase in
			switch phase {
			case .sharing, .paused: onClose()
			case .failed, .ended: withAnimation(.linear(duration: 0.4)) { shake += 1 }
			default: break
			}
		}
		.onKeyPress(.escape) {
			if isConnecting { session.stop() } else { onClose() }
			return .handled
		}
	}

	private var background: some View {
		ZStack {
			Brand.ink
			RadialGradient(
				colors: [Brand.mint.opacity(0.10), .clear], center: .init(x: 0.5, y: 0), startRadius: 0, endRadius: 280)
		}
		.ignoresSafeArea()
	}

	private var codeField: some View {
		ZStack {
			// Campo real, invisible: recibe teclado, pegado y borrado; las celdas solo lo pintan.
			TextField("", text: $code)
				.textFieldStyle(.plain)
				.focused($focused)
				.opacity(0.01)
				.frame(width: 1, height: 1)
				.disabled(isConnecting)
				.onChange(of: code) { _, value in
					let normalized = RoomCode.normalize(value)
					if normalized != value { code = normalized }
					if errorMessage != nil { errorDismissed = true }
					if RoomCode.isValid(normalized) { connect() }
				}
				.onSubmit(connect)

			HStack(spacing: 10) {
				ForEach(0..<RoomCode.length, id: \.self) { index in
					let characters = Array(code)
					CodeCell(
						character: index < characters.count ? characters[index] : nil,
						isActive: focused && index == min(characters.count, RoomCode.length - 1) && !isConnecting,
						look: look, index: index)
				}
			}
			.modifier(ShakeEffect(animatableData: shake))
			.contentShape(Rectangle())
			.onTapGesture { focused = true }
		}
	}

	@ViewBuilder
	private var statusArea: some View {
		if serverMissing {
			Button(action: onOpenSettings) {
				Text("Set the server address first")
					.font(.system(size: 13, weight: .medium, design: .rounded))
					.foregroundStyle(Brand.mint)
			}
			.buttonStyle(.plain)
		} else if let message = errorMessage {
			Text(message)
				.font(.system(size: 13, design: .rounded))
				.foregroundStyle(Brand.coral)
				.multilineTextAlignment(.center)
				.fixedSize(horizontal: false, vertical: true)
		} else if isConnecting {
			Text(StatusText.line(for: session.phase))
				.font(.system(size: 13, design: .rounded))
				.foregroundStyle(Brand.muted)
		} else {
			Text("Press Esc to cancel")
				.font(.system(size: 12, design: .rounded))
				.foregroundStyle(Brand.faint)
		}
	}

	private func connect() {
		guard RoomCode.isValid(code), !serverMissing, !session.phase.isActive else { return }
		attempted = true
		errorDismissed = false
		session.connect(code: code, serverURL: serverURL)
	}
}

import AmbulandoCore
import SwiftUI
import UniformTypeIdentifiers

/// Grandparent Chat's restricted HTTPS-only setup. Ambulando's Add workspace flow is `AddWorkspaceView`.
struct GrandparentConnectView: View {
    @Environment(AppModel.self) private var model
    @State private var origin = ""
    @State private var chooseQrImage = false
    @State private var checkEpoch = 0
    @State private var workspaceQr: WorkspaceConnection?
    @State private var workspaceEnvelope = ""
    @State private var descriptor: NStackDescriptor?
    @State private var checkError: String?
    @State private var working = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                BrandHeader(subtitle: "One family conversation, kept simple.").padding(.top, 32)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Connect to your NStack").font(Amb.editorial).foregroundStyle(Amb.itemHeading)
                    Text("Enter the web address (https://…) of your family's NStack. \(Product.name) checks it, then shows the spaces your account can open.")
                        .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    TextField("https://your-nstack.example", text: $origin)
                        .urlEntry().autocorrectionDisabled()
                        .padding(10).background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                        .onChange(of: origin) { descriptor = nil; workspaceQr = nil; checkError = nil; checkEpoch += 1 }
                    Button("Scan connection QR image") { chooseQrImage = true }.disabled(working)
                    if let checkError { Notice(tone: .error, text: checkError) }
                    if let descriptor { DescriptorSummary(descriptor: descriptor) }
                    if let notice = model.notice { Notice(tone: .error, text: notice) }
                    if let qr = workspaceQr {
                        Text(qr.name ?? "NStack workspace").font(.amb(.headline))
                        Text("Confirm only if you trust the QR source. Your signed-in identity must already have access.")
                        Text(qr.transports.https?.url ?? "")
                        Button("Confirm and verify workspace") {
                            working = true
                            Task {
                                do { try await model.connectWorkspaceQr(workspaceEnvelope, mode: "https") }
                                catch { checkError = error.localizedDescription }
                                working = false
                            }
                        }.buttonStyle(PrimaryButtonStyle()).disabled(working)
                    } else if descriptor == nil {
                        Button { check() } label: { label("Check address") }
                            .buttonStyle(PrimaryButtonStyle()).disabled(origin.isEmpty || working)
                    } else {
                        Button {
                            working = true
                            Task { await model.connect(origin); working = false }
                        } label: { label("Continue") }
                            .buttonStyle(PrimaryButtonStyle()).disabled(working)
                    }
                }
                .ambCard()
            }
            .padding(20)
        }
        .onDisappear { checkEpoch += 1 }
        .fileImporter(isPresented: $chooseQrImage, allowedContentTypes: [.image]) { result in
            do {
                origin = try QRImageReader.read(try result.get())
                descriptor = nil; workspaceQr = nil; checkError = nil
            } catch { checkError = error.localizedDescription }
        }
    }

    private func label(_ text: String) -> some View {
        Group { if working { ProgressView().tint(Amb.primaryForeground) } else { Text(text) } }
    }

    private func check() {
        working = true
        checkEpoch += 1
        let epoch = checkEpoch
        Task {
            defer { working = false }
            do {
                if origin.hasPrefix("nstack:workspace:") {
                    let qr = try WorkspaceConnection.parse(origin)
                    workspaceEnvelope = origin; workspaceQr = qr
                } else { descriptor = try await model.checkDescriptor(origin) }
            } catch { if checkEpoch == epoch { checkError = error.localizedDescription } }
        }
    }
}

struct DescriptorSummary: View {
    let descriptor: NStackDescriptor
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("NStack found (\(descriptor.tower?.availability?.status ?? "status unknown"))", systemImage: "checkmark.seal")
                .font(.amb(.subheadline).weight(.semibold)).foregroundStyle(descriptor.advertisesFIPS ? Amb.warning : Amb.success)
            if descriptor.advertisesFIPS {
                Text("It also advertises a FIPS service, which this \(Device.name) app does not use; it connects over HTTPS only.")
                    .font(.amb(.caption)).foregroundStyle(Amb.warning)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Amb.accent.opacity(0.6), in: RoundedRectangle(cornerRadius: Amb.radiusControl))
    }
}

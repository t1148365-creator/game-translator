import SwiftUI

struct ContentView: View {
    @StateObject private var store = WebViewStore()
    @State private var result: CaptureResult?
    @State private var status = "سجّل دخولك وابدأ اللعب، ثم اضغط زر الالتقاط"
    @State private var busy = false
    @State private var controlsHidden = false

    var body: some View {
        ZStack {
            XboxWebView(store: store)
                .ignoresSafeArea()

            if !controlsHidden {
                VStack(spacing: 10) {
                    HStack {
                        Text("اختبار الالتقاط 0.1.0")
                            .font(.headline)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.65))
                            .foregroundColor(.white)
                            .cornerRadius(10)
                        Spacer()
                        if store.isLoading {
                            ProgressView()
                                .padding(6)
                                .background(Color.black.opacity(0.65))
                                .cornerRadius(10)
                        }
                        Button("تحديث الصفحة") { store.reload() }
                            .font(.headline)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.65))
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }

                    Spacer()

                    if let result = result {
                        resultPanel(result)
                    }

                    Text(status)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.65))
                        .foregroundColor(.white)
                        .cornerRadius(10)

                    HStack(spacing: 12) {
                        captureButton(title: "التقاط Canvas", color: .blue) {
                            await runCanvas()
                        }
                        captureButton(title: "التقاط ReplayKit", color: .green) {
                            await runReplayKit()
                        }
                    }
                }
                .padding(12)
            }
        }
    }

    private func captureButton(title: String, color: Color,
                               action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            Text(title)
                .font(.title3.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(busy ? Color.gray : color)
                .foregroundColor(.white)
                .cornerRadius(14)
        }
        .disabled(busy)
    }

    private func resultPanel(_ result: CaptureResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("نتيجة \(result.method)")
                    .font(.headline)
                Spacer()
                Button("إغلاق") { self.result = nil }
                    .font(.headline)
            }
            Image(uiImage: result.image)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 150)
                .cornerRadius(8)
            Text(result.text.isEmpty ? "(لم يُقرأ أي نص)" : result.text)
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.layoutDirection, .leftToRight)
            Text("زمن الالتقاط: \(result.captureMs)ms — زمن القراءة OCR: \(result.ocrMs)ms")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding(12)
        .background(Color(.systemBackground).opacity(0.95))
        .cornerRadius(14)
    }

    @MainActor
    private func runCanvas() async {
        guard let webView = store.webView else {
            status = "الصفحة غير جاهزة بعد"
            return
        }
        busy = true
        status = "جارٍ الالتقاط بـ Canvas…"
        do {
            result = try await CaptureEngine.captureViaCanvas(webView: webView)
            status = "تم الالتقاط بـ Canvas"
        } catch {
            status = error.localizedDescription
        }
        busy = false
    }

    @MainActor
    private func runReplayKit() async {
        busy = true
        status = "جارٍ الالتقاط بـ ReplayKit…"
        // نخفي أزرارنا حتى لا تظهر في الصورة الملتقطة من الشاشة.
        controlsHidden = true
        try? await Task.sleep(nanoseconds: 500_000_000)
        do {
            let captured = try await CaptureEngine.captureViaReplayKit()
            controlsHidden = false
            result = captured
            status = "تم الالتقاط بـ ReplayKit"
        } catch {
            controlsHidden = false
            status = error.localizedDescription
        }
        busy = false
    }
}

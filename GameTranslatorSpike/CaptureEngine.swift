import UIKit
import WebKit
import ReplayKit
import Vision
import CoreImage

/// نتيجة التقاط واحد: القصاصة، النص المقروء، وزمن كل خطوة.
struct CaptureResult {
    let method: String
    let image: UIImage
    let text: String
    let captureMs: Int
    let ocrMs: Int
}

enum CaptureError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

enum CaptureEngine {
    /// نسبة شريط الترجمة من أسفل الصورة (35%).
    static let stripFraction: Double = 0.35

    // MARK: - الطريقة 1: رسم عنصر الفيديو على Canvas بـ JavaScript

    @MainActor
    static func captureViaCanvas(webView: WKWebView) async throws -> CaptureResult {
        let start = Date()
        let script = """
        (function() {
          function findVideo(doc) {
            var best = null, bestArea = 0;
            try {
              var videos = doc.querySelectorAll('video');
              for (var i = 0; i < videos.length; i++) {
                var v = videos[i];
                var area = (v.videoWidth || 0) * (v.videoHeight || 0);
                if (area > bestArea) { bestArea = area; best = v; }
              }
              var frames = doc.querySelectorAll('iframe');
              for (var j = 0; j < frames.length; j++) {
                try {
                  var inner = findVideo(frames[j].contentDocument);
                  if (inner) {
                    var a = (inner.videoWidth || 0) * (inner.videoHeight || 0);
                    if (a > bestArea) { bestArea = a; best = inner; }
                  }
                } catch (e) { /* iframe من أصل مختلف: نتجاهله */ }
              }
            } catch (e) {}
            return best;
          }
          var video = findVideo(document);
          if (!video) return JSON.stringify({ok:false, error:'no-video'});
          if (!video.videoWidth || !video.videoHeight) return JSON.stringify({ok:false, error:'video-not-ready'});
          var vw = video.videoWidth, vh = video.videoHeight;
          var stripH = Math.floor(vh * \(stripFraction));
          var canvas = document.createElement('canvas');
          canvas.width = vw;
          canvas.height = stripH;
          var ctx = canvas.getContext('2d');
          try {
            ctx.drawImage(video, 0, vh - stripH, vw, stripH, 0, 0, vw, stripH);
            var data = canvas.toDataURL('image/jpeg', 0.85);
            return JSON.stringify({ok:true, width:vw, height:stripH, data:data});
          } catch (e) {
            return JSON.stringify({ok:false, error:'draw-failed: ' + e.message});
          }
        })();
        """

        let raw = try await webView.evaluateJavaScript(script)
        guard let jsonText = raw as? String,
              let jsonData = jsonText.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw CaptureError.message("رد غير مفهوم من الصفحة")
        }
        guard object["ok"] as? Bool == true else {
            let reason = object["error"] as? String ?? "unknown"
            throw CaptureError.message("Canvas فشل: \(reason)")
        }
        guard let dataURL = object["data"] as? String,
              let comma = dataURL.firstIndex(of: ","),
              let imageData = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              let image = UIImage(data: imageData) else {
            throw CaptureError.message("الصورة الراجعة غير صالحة")
        }
        let captureMs = Int(Date().timeIntervalSince(start) * 1000)
        let (text, ocrMs) = try await recognizeText(in: image)
        return CaptureResult(method: "Canvas", image: image, text: text,
                             captureMs: captureMs, ocrMs: ocrMs)
    }

    // MARK: - الطريقة 2: ReplayKit يلتقط شاشة التطبيق نفسه

    static func captureViaReplayKit() async throws -> CaptureResult {
        let start = Date()
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            throw CaptureError.message("ReplayKit غير متاح على هذا الجهاز")
        }

        let image: UIImage = try await withCheckedThrowingContinuation { continuation in
            var finished = false
            let lock = NSLock()

            func finish(_ result: Result<UIImage, Error>) {
                lock.lock()
                let already = finished
                finished = true
                lock.unlock()
                guard !already else { return }
                recorder.stopCapture { _ in }
                continuation.resume(with: result)
            }

            recorder.startCapture(handler: { sampleBuffer, bufferType, error in
                if let error = error {
                    finish(.failure(error))
                    return
                }
                guard bufferType == .video,
                      let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                    return
                }
                let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
                let extent = ciImage.extent
                // إحداثيات Core Image أصلها أسفل اليسار: الشريط السفلي يبدأ من y=0.
                let stripRect = CGRect(x: extent.origin.x,
                                       y: extent.origin.y,
                                       width: extent.width,
                                       height: extent.height * CGFloat(stripFraction))
                let cropped = ciImage.cropped(to: stripRect)
                let context = CIContext()
                guard let cgImage = context.createCGImage(cropped, from: stripRect) else {
                    finish(.failure(CaptureError.message("تعذّر تحويل الإطار إلى صورة")))
                    return
                }
                finish(.success(UIImage(cgImage: cgImage)))
            }, completionHandler: { error in
                if let error = error {
                    finish(.failure(error))
                }
            })

            // مهلة أمان: لا نعلّق للأبد إن لم يصل إطار.
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                finish(.failure(CaptureError.message("لم يصل إطار خلال 8 ثوانٍ")))
            }
        }

        let captureMs = Int(Date().timeIntervalSince(start) * 1000)
        let (text, ocrMs) = try await recognizeText(in: image)
        return CaptureResult(method: "ReplayKit", image: image, text: text,
                             captureMs: captureMs, ocrMs: ocrMs)
    }

    // MARK: - OCR إنجليزي محلي بـ Vision

    static func recognizeText(in image: UIImage) async throws -> (String, Int) {
        guard let cgImage = image.cgImage else {
            throw CaptureError.message("لا توجد صورة للقراءة")
        }
        return try await Task.detached(priority: .userInitiated) {
            let start = Date()
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["en-US"]
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0.05

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])
            let lines = (request.results ?? []).compactMap {
                $0.topCandidates(1).first?.string
            }
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            return (lines.joined(separator: "\n"), ms)
        }.value
    }
}

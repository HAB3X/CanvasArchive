import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Remote asset localisation (S3 / CloudFront)")
struct RemoteAssetTests {

    @Test("Instructure S3 upload buckets and CloudFront are downloadable hosts")
    func hostAllowlist() {
        #expect(CanvasAssetHosts.isDownloadableAssetHost(
            "instructure-uploads-apse2.s3.ap-southeast-2.amazonaws.com"))
        #expect(CanvasAssetHosts.isDownloadableAssetHost("instructure-uploads.s3.amazonaws.com"))
        #expect(CanvasAssetHosts.isDownloadableAssetHost("du11hjcvx0uqb.cloudfront.net"))
        #expect(CanvasAssetHosts.isDownloadableAssetHost("inst-fs-iad-prod.inscloud.net"))
        #expect(CanvasAssetHosts.isDownloadableAssetHost("griffith-prod.instructuremedia.com"))
        // Not ours.
        #expect(!CanvasAssetHosts.isDownloadableAssetHost("example.com"))
        #expect(!CanvasAssetHosts.isDownloadableAssetHost("s3.amazonaws.com"))
        #expect(!CanvasAssetHosts.isDownloadableAssetHost(nil))
    }

    @Test("An <img> on an Instructure S3 bucket resolves to a downloadable image ref + local path")
    func s3ImageLocalised() throws {
        let r = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 30757)
        let raw = "https://instructure-uploads-apse2.s3.ap-southeast-2.amazonaws.com/" +
                  "account_91/attachments/9/diagram.png?X-Amz-Signature=abc"
        let res = try #require(r.resolve(rawValue: raw, tag: "img", attr: "src"))
        let ref = try #require(res.ref)
        #expect(ref.kind == .image)
        #expect(ref.canvasFileID == nil)
        #expect(ref.plannedRelativePath.hasPrefix("assets/"))
        #expect(ref.plannedRelativePath.hasSuffix(".png"))
        #expect(res.rewrittenTarget == ref.plannedRelativePath)
    }

    @Test("Same S3 URL always plans the same local path (dedupe)")
    func s3PathDeterministic() {
        let r = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 1)
        let raw = "https://du11hjcvx0uqb.cloudfront.net/attachments/5/pic.jpg"
        let a = r.resolve(rawValue: raw, tag: "img", attr: "src")?.ref?.plannedRelativePath
        let b = r.resolve(rawValue: raw, tag: "img", attr: "src")?.ref?.plannedRelativePath
        #expect(a != nil && a == b)
    }

    @Test("keepRemote policy leaves a CDN image untouched")
    func keepRemotePolicy() {
        let r = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 1,
                                       remoteAssetPolicy: .keepRemote)
        let res = r.resolve(rawValue: "https://du11hjcvx0uqb.cloudfront.net/a/pic.jpg",
                            tag: "img", attr: "src")
        #expect(res?.ref == nil)
        #expect(res?.rewrittenTarget == nil)
    }

    @Test("default policy now pulls an <img> from any host; keepRemote is the opt-out")
    func imageLocalizationDefaults() {
        let raw = "https://cdn.example.com/lecture/fig1.png"

        // Default is .localizeAll — an offline archive should render every image.
        let dflt = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 1)
        #expect(dflt.resolve(rawValue: raw, tag: "img", attr: "src")?.ref?.kind == .image)

        // .keepRemote leaves it untouched.
        let keep = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 1,
                                           remoteAssetPolicy: .keepRemote)
        #expect(keep.resolve(rawValue: raw, tag: "img", attr: "src")?.ref == nil)

        // A plain <a> link on a non-asset host is still left alone regardless.
        #expect(dflt.resolve(rawValue: "https://en.wikipedia.org/wiki/Beta", tag: "a", attr: "href")?.ref == nil)
    }

    @Test("A non-Canvas host that is not an asset host still leaves plain links alone")
    func nonAssetHostLinkUntouched() {
        let r = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 1)
        let res = r.resolve(rawValue: "https://en.wikipedia.org/wiki/Beta", tag: "a", attr: "href")
        #expect(res?.ref == nil)
        #expect(res?.rewrittenTarget == nil)
    }
}

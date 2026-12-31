import PellarCore
import Testing

@testable import PellarCLI

@Suite("store-page confirmation preview")
struct ProductPagePreviewTests {
    /// The template cannot see whether the page version is approved; on an
    /// approved page ASC applies new promotional text live, without review.
    @Test("a promotional text update is confirmed as customer-visible, showing old and new text")
    func promotionalTextIsCustomerVisible() {
        #expect(ProductPagePreview.customerVisible(.init(id: "promo", action: .updatePageLocalization)))
        let en = ProductPagePreview.line(.init(id: "promo-en", action: .updatePageLocalization, page: .init(id: "page-1"),
            version: .init(id: "version-1"), localizationID: "l-en", locale: "en-US", promotionalText: "New", baselinePromotionalText: "Old"))
        #expect(en.contains("page existing page-1") && en.contains("version existing version-1") && en.contains("locale en-US"))
        #expect(en.contains("\"Old\" -> \"New\"") && en.contains("without review"))
        let zh = ProductPagePreview.line(.init(id: "promo-zh", action: .updatePageLocalization, page: .init(id: "page-1"),
            version: .init(id: "version-1"), localizationID: "l-zh", locale: "zh-Hans", promotionalText: "新", baselinePromotionalText: "旧"))
        #expect(zh.contains("locale zh-Hans") && zh.contains("\"旧\" -> \"新\""))
    }

    @Test("the signing account reads as plain text")
    func signerText() {
        #expect(ProductPagePreview.signer(.team(issuerID: "issuer", keyID: "KEY1")) == "team key KEY1 (issuer issuer)")
        #expect(ProductPagePreview.signer(.individual(keyID: "KEY2")) == "individual key KEY2")
    }

    @Test("creating drafts stays non-customer-visible")
    func draftsAreNotVisible() {
        for action in [ProductPageAction.createPage, .createPageVersion, .createPageLocalization,
            .createExperiment, .createTreatment, .createTreatmentLocalization] {
            #expect(!ProductPagePreview.customerVisible(.init(id: "draft", action: action)))
        }
    }

    @Test("standalone review confirmation names exact assets without promising publication")
    func assetReviewPreview() {
        let line = ProductPagePreview.line(.init(id: "review", action: .submitLibraryAssets, platform: "IOS",
            libraryID: "library", reviewVersionID: "live", reviewAssets: [
                .init(id: "image", mediaType: "IMAGE", fileName: "header.png", fileSize: 100,
                    category: "CREATIVE_ASSETS", specID: "header-spec")]))
        #expect(line.contains("library library") && line.contains("live version live") && line.contains("IOS"))
        #expect(line.contains("header.png") && line.contains("image") && line.contains("header-spec"))
        #expect(line.contains("no app version submission, placements or customer publication"))
        #expect(!ProductPagePreview.customerVisible(.init(id: "review", action: .submitLibraryAssets)))
    }
}

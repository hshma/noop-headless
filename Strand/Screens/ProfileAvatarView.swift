import SwiftUI
import Foundation
import StrandDesign
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - ProfileAvatarView
//
// The one reusable avatar element: renders the user's chosen on-device photo (Circle-cropped)
// if set, else the existing `person.crop.circle` SF Symbol fallback. Takes a `size` so the
// compact Today header and the large Settings row reuse the same view. Pure presentation — it's
// handed the stored JPEG bytes (`ProfileStore.avatarImageData`); it never touches storage.
//
// LOCAL-ONLY: the photo lives in UserDefaults on this device and is never uploaded (NOOP is
// fully offline). This view just draws whatever bytes it's given.

struct ProfileAvatarView: View {
    /// The stored profile photo bytes, or nil to show the default icon.
    var imageData: Data?
    /// Diameter in points (header ≈ 25–26, Settings ≈ 64).
    var size: CGFloat
    /// Icon tint for the fallback symbol (defaults to the header's secondary text tone).
    var fallbackTint: Color = StrandPalette.textSecondary

    init(imageData: Data?, size: CGFloat, fallbackTint: Color = StrandPalette.textSecondary) {
        self.imageData = imageData
        self.size = size
        self.fallbackTint = fallbackTint
    }

    var body: some View {
        if let image = decodedImage {
            image
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
                // A faint hairline ring so the photo edge reads cleanly on any card/canvas.
                .overlay(Circle().strokeBorder(StrandPalette.hairline, lineWidth: 1))
        } else {
            // Fallback: the NOOP loop BrandMark (the green ring + white core) instead of a generic
            // person glyph — the default avatar is now on-brand. BrandMark is intrinsically square and
            // sized off a single edge length, so it fills the same `size` footprint a photo / the old
            // symbol did, keeping the header and Settings layouts unchanged.
            BrandMark(size: size)
                .frame(width: size, height: size)
        }
    }

    /// Decode the stored bytes through the platform bitmap type (`NSImage`/`UIImage`) into a
    /// SwiftUI `Image` via the shared `Image(platformImage:)` bridge. nil on no data / bad bytes.
    private var decodedImage: Image? {
        guard let imageData, let platform = PlatformImage(data: imageData) else { return nil }
        return Image(platformImage: platform)
    }
}

// MARK: - Avatar downscaling
//
// `AvatarImage.downscaledJPEG` lives in System/AvatarImage.swift now (shared with BackgroundImageStore),
// so the headless iOS build can exclude this screen without losing the resize helper.

#if DEBUG
#Preview("ProfileAvatar") {
    VStack(spacing: 24) {
        // Fallback (no photo) at header + Settings sizes.
        HStack(spacing: 24) {
            ProfileAvatarView(imageData: nil, size: 26)
            ProfileAvatarView(imageData: nil, size: 64)
        }
        Text("No photo → person.crop.circle fallback")
            .font(StrandFont.footnote).foregroundStyle(StrandPalette.textTertiary)
    }
    .padding(40)
    .frame(width: 360, height: 240)
    .background(StrandPalette.surfaceBase)
    .preferredColorScheme(.dark)
}
#endif

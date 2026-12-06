import SwiftUI

/// Mac design tokens (v1.1.20, Floating Chrome).
///
/// Pure SwiftUI values, so this file compiles on iOS too — but the tokens
/// are only USED on Mac (MacSupport.isMac branches and Mac-only files).
/// iOS keeps DesignSystem.swift untouched: its radii, cards and spacing
/// stay exactly as they are.
/// The brief asks for restrained radii, native materials and compact
/// desktop spacing instead of the iOS look (card radius 20, big cards).
enum MacDesign {
    /// Width of the slide-in browser sidebar overlay.
    static let sidebarWidth: CGFloat = 264
    /// Max width of the floating pill toolbar (K).
    static let floatingPillMaxWidth: CGFloat = 720
    /// Restrained Mac corner radii (no oversized cards).
    static let cornerRadius: CGFloat = 10
    static let cardRadius: CGFloat = 12
    /// Compact Mac spacing.
    static let spacing: CGFloat = 8
    static let sectionSpacing: CGFloat = 16
    /// Compact Mac row height for tables and lists.
    static let rowHeight: CGFloat = 28
}

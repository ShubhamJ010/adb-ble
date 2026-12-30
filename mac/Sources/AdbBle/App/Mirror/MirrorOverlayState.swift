enum MirrorOverlayState: Equatable {
    case loading(title: String, subtitle: String, package: String?)
    case asleep
    case lockedPin
    case privateScreen
}

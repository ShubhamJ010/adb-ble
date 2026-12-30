import Foundation
import Observation

@Observable
final class MediaStore {
    var macMediaState: PhoneMediaState?
    @ObservationIgnored var mediaRemoteSource = MediaRemoteSource()
    @ObservationIgnored var macMediaKey: String?
    var lastMediaInfo: MediaRemoteSource.Info?
    var mediaState: PhoneMediaState?
}

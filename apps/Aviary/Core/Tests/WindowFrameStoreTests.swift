import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct WindowFrameStoreTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @Test func theSavedFrameComesBack() {
        let store = WindowFrameStore(defaults: MemoryDefaults())
        #expect(store.frame(screens: [screen]) == nil)
        store.save(CGRect(x: 100, y: 50, width: 900, height: 600))
        #expect(store.frame(screens: [screen]) == CGRect(x: 100, y: 50, width: 900, height: 600))
    }

    @Test func itIsNeverLargerThanItsScreenNorOffIt() {
        let store = WindowFrameStore(defaults: MemoryDefaults())
        store.save(CGRect(x: 2000, y: -100, width: 1800, height: 1000))
        #expect(store.frame(screens: [screen]) == screen)
        let second = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        #expect(
            store.frame(screens: [screen, second])
                == CGRect(x: 1560, y: 0, width: 1800, height: 1000))
    }
}

import Foundation

/// Show frames directly (experimental, off by default; #864, Battery saver
/// group): the (i) text, apart from the UI so `swift run features-tests`
/// checks what it claims. Its numbers are the mini's A/B rows of 3.6.1
/// (work/release-3.6.1/gfx/notes.md); a figure goes in only when measured.
public enum PresentDirectInfo {
    public static let text = "Experimental. The VM's own picture of its screen goes on the window as it is: the Mac no longer copies every frame into a picture of its own first, so its GPU has less to do. No saving measured yet: on our test Mac the numbers were too noisy to show one. The same picture: the Mac waits for the VM's drawing before each frame goes up, and a frame the VM draws again while the Mac still shows it is moved to a spare first, so it never changes on screen. The trade: the VM's own frames come late a little more often (in the contributor's tests about one more late frame every 2 to 5 seconds at 120 Hz). With Extra brightness on, frames are still copied as before. Not yet tested with HDR on an XDR display or on M1 and M2 Macs. GPU safe mode turns it off. Off: every frame is copied as before. Counts from the next start of the VM."
}

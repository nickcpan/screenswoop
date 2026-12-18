# Keyboard input and session boundaries

ScreenSwoop Direct uses its running macOS process to post keyboard and pointer
events. Enable Screen Recording and Accessibility in Direct using **Share This Mac**.
The Direct build requires no privileged helper or launch agent.

Lock-screen input depends on the permissions and capabilities of the active macOS
session. Keep a local way to unlock the Mac when testing. ScreenSwoop cannot unlock
FileVault before macOS starts or guarantee control after switching users or signing out.

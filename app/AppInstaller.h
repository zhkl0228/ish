//
//  AppInstaller.h
//  iSH
//
//  /proc/ish/install: an app a program signed in the root (ipa-install),
//  installed on this device by the app itself, natively: a program's own
//  upload runs the tunnel's TCP and TLS under emulation, where the app runs
//  them on the CPU. The signed app's files are read where the root keeps
//  them (the host directory of the mount its guest path is on), uploaded to
//  the device's PublicStaging with AFC, in place of an earlier upload of the
//  same name, and installed from there as a Developer app (installation_proxy),
//  which replaces the app even while it runs, iSH too. Through the tunnel the
//  built-in JIT uses, which the program brings up first (/proc/ish/tunnel),
//  with the JIT's pairing file (app/idevice/build.sh builds its idevice).
//
//  write: the signed .app's guest path, absolute and normalized; the write
//         returns once it is installed, 0, or with the error (why in a read)
//  read:  state: idle, connecting, uploading, installing, installed, failed
//         app: the .app's name
//         uploaded: bytes and files, of how many
//         installed: installd's percent
//         why: (failed) what failed
//

// /proc/ish/install's do_app_install and get_app_install_report (fs/proc/ish.h)
int app_install_action(const char *bytes, size_t size);
char *app_install_report(void);

#ifndef TARGET_NATIVE_TUN_H
#define TARGET_NATIVE_TUN_H
int target_open_tun(void);
int target_activate_tun(int fd);
int target_verify_tun(int fd);
#endif

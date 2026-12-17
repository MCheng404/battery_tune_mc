/* uevent_listener: minimal static arm64 helper for charge_guard.
   Subscribes to NETLINK_KOBJECT_UEVENT and prints one token per *meaningful*
   power_supply change: charger online/present or battery charge status.
   Capacity/current/temp noise is filtered so the guard is not woken every
   time the kernel emits a routine update.

   Build:
   clang --target=aarch64-linux-gnu -nostdlib -static -O2 \
     -Wl,-e,_start -Wl,--build-id=none -o uevent_listener uevent_listener.c
*/

struct sockaddr_nl {
  unsigned short nl_family;
  unsigned short nl_pad;
  unsigned int nl_pid;
  unsigned int nl_groups;
};

struct iovec {
  void *iov_base;
  unsigned long iov_len;
};

/* arm64 kernel struct user_msghdr */
struct msghdr {
  void *msg_name;
  unsigned int msg_namelen;
  int __pad0;
  struct iovec *msg_iov;
  unsigned long msg_iovlen;
  void *msg_control;
  unsigned long msg_controllen;
  unsigned int msg_flags;
  int __pad1;
};

struct cmsghdr {
  unsigned long cmsg_len;
  int cmsg_level;
  int cmsg_type;
};

struct ucred {
  int pid;
  unsigned int uid;
  unsigned int gid;
};

/* one tracked supply */
struct slot {
  char name[40];
  char sig[32];
  int used;
};

static long sc3(long n, long a, long b, long c) {
  register long x8 asm("x8") = n;
  register long x0 asm("x0") = a;
  register long x1 asm("x1") = b;
  register long x2 asm("x2") = c;
  asm volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2) : "memory");
  return x0;
}

static long sc6(long n, long a, long b, long c, long d, long e, long f) {
  register long x8 asm("x8") = n;
  register long x0 asm("x0") = a;
  register long x1 asm("x1") = b;
  register long x2 asm("x2") = c;
  register long x3 asm("x3") = d;
  register long x4 asm("x4") = e;
  register long x5 asm("x5") = f;
  asm volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5) : "memory");
  return x0;
}

static void sys_exit(long code) {
  register long x8 asm("x8") = 93;
  register long x0 asm("x0") = code;
  asm volatile("svc #0" :: "r"(x8), "r"(x0) : "memory");
  __builtin_unreachable();
}

static int same(const char *a, const char *b) {
  while (*a && *b && *a == *b) { a++; b++; }
  return *a == *b;
}

static int starts(const char *s, const char *p) {
  while (*p) { if (*s++ != *p++) return 0; }
  return 1;
}

/* copy field value (up to len) from "KEY=value\0" pointer.
   Kernel uevent records are NUL-delimited, so spaces are part of the value
   (e.g. "Not charging") and must not terminate it. */
static void copyval(char *dst, int len, const char *kv) {
  int i = 0;
  while (kv[i] && kv[i] != '=') i++;
  if (kv[i] == '=') i++;
  int j = 0;
  while (kv[i] && kv[i] != '\n' && j < len - 1) dst[j++] = kv[i++];
  dst[j] = 0;
}

void _start(void) {
  int fd = (int)sc3(198, 16, 2, 15); /* socket(AF_NETLINK, SOCK_DGRAM, NETLINK_KOBJECT_UEVENT) */
  if (fd < 0) sys_exit(1);

  struct sockaddr_nl addr;
  addr.nl_family = 16;
  addr.nl_pad = 0;
  addr.nl_pid = 0;
  addr.nl_groups = 1;
  if (sc3(200, fd, (long)&addr, sizeof(addr)) < 0) sys_exit(1);

  /* Ask for SCM_CREDENTIALS so only messages sent by the kernel (pid 0) are
     accepted; unprivileged userspace cannot forge a uevent wakeup token. */
  int one = 1;
  sc6(208, fd, 1 /* SOL_SOCKET */, 16 /* SO_PASSCRED */, (long)&one, sizeof(one), 0);

  struct slot slots[8];
  for (int i = 0; i < 8; i++) { slots[i].used = 0; slots[i].name[0] = 0; slots[i].sig[0] = 0; }

  char buf[8192];
  union { long align; char b[64]; } ctrl;
  char name[40], sig[32], v[16];

  for (;;) {
    struct iovec iov;
    iov.iov_base = buf;
    iov.iov_len = sizeof(buf) - 1;
    struct msghdr msg;
    msg.msg_name = 0;
    msg.msg_namelen = 0;
    msg.__pad0 = 0;
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = (void *)ctrl.b;
    msg.msg_controllen = sizeof(ctrl.b);
    msg.msg_flags = 0;
    msg.__pad1 = 0;
    long n = sc3(212 /* recvmsg */, fd, (long)&msg, 0);
    if (n <= 0) {
      if (n < 0) sys_exit(2);
      continue;
    }
    int kernel = 0;
    if (msg.msg_controllen >= sizeof(struct cmsghdr) + sizeof(struct ucred)) {
      struct cmsghdr *c = (struct cmsghdr *)ctrl.b;
      if (c->cmsg_len >= sizeof(struct cmsghdr) + sizeof(struct ucred) &&
          c->cmsg_level == 1 /* SOL_SOCKET */ && c->cmsg_type == 2 /* SCM_CREDENTIALS */) {
        struct ucred *cr = (struct ucred *)(ctrl.b + sizeof(struct cmsghdr));
        if (cr->pid == 0) kernel = 1;
      }
    }
    if (!kernel) continue;
    buf[n] = 0;

    int is_power_supply = 0;
    for (long i = 0; i < n; i++) {
      if (i != 0 && buf[i - 1] != 0) continue;
      const char *kv = buf + i;
      if (starts(kv, "SUBSYSTEM=power_supply") && kv[22] == 0) { is_power_supply = 1; break; }
    }
    if (!is_power_supply) continue;

    name[0] = 0; sig[0] = 0;
    int has_status = 0, has_online = 0, has_present = 0;

    for (long i = 0; i < n; i++) {
      if (i != 0 && buf[i - 1] != 0) continue;
      const char *kv = buf + i;
      if (starts(kv, "POWER_SUPPLY_NAME=")) {
        copyval(name, sizeof(name), kv);
      } else if (starts(kv, "POWER_SUPPLY_STATUS=")) {
        copyval(v, sizeof(v), kv);
        /* s:<status> */
        sig[0] = 's'; sig[1] = ':';
        int j = 2;
        for (int k = 0; v[k] && j < 30; k++) sig[j++] = v[k];
        sig[j] = 0;
        has_status = 1;
      } else if (starts(kv, "POWER_SUPPLY_ONLINE=")) {
        copyval(v, sizeof(v), kv);
        sig[0] = 'o'; sig[1] = ':';
        int j = 2;
        for (int k = 0; v[k] && j < 30; k++) sig[j++] = v[k];
        sig[j] = 0;
        has_online = 1;
      } else if (starts(kv, "POWER_SUPPLY_PRESENT=")) {
        copyval(v, sizeof(v), kv);
        if (!has_online) {
          sig[0] = 'p'; sig[1] = ':';
          int j = 2;
          for (int k = 0; v[k] && j < 30; k++) sig[j++] = v[k];
          sig[j] = 0;
        }
        has_present = 1;
      }
    }

    if (!name[0]) continue;
    /* only supplies whose online/status drives charger decisions */
    if (!has_status && !has_online && !has_present) continue;

    int found = -1, freei = -1;
    for (int i = 0; i < 8; i++) {
      if (!slots[i].used) { if (freei < 0) freei = i; continue; }
      if (same(slots[i].name, name)) { found = i; break; }
    }
    if (found < 0) {
      if (freei < 0) continue; /* too many supplies; ignore */
      found = freei;
      slots[found].used = 1;
      int j = 0;
      while (name[j] && j < 39) { slots[found].name[j] = name[j]; j++; }
      slots[found].name[j] = 0;
      slots[found].sig[0] = 0;
    }
    if (same(slots[found].sig, sig)) continue;
    int j = 0;
    while (sig[j] && j < 31) { slots[found].sig[j] = sig[j]; j++; }
    slots[found].sig[j] = 0;

    sc3(64, 1, (long)"e\n", 2); /* wake the guard */
  }
}
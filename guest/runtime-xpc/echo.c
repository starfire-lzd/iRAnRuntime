// SPDX-License-Identifier: GPL-3.0-or-later
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>
#include <xpc/xpc.h>

extern char **environ;

typedef xpc_connection_t (*create_named_fn)(const char *, dispatch_queue_t, uint64_t);
typedef pid_t (*get_peer_pid_fn)(xpc_connection_t);

// libxpc pipe entry points exported by the iPhoneOS SDK's libSystem stub.
extern xpc_object_t xpc_pipe_create_from_port(mach_port_t port, uint64_t flags);
extern int xpc_pipe_routine(xpc_object_t pipe, xpc_object_t request, xpc_object_t *reply);
extern int xpc_pipe_receive(mach_port_t port, xpc_object_t *request);
extern int xpc_pipe_routine_reply(xpc_object_t reply);

static int fail(const char *stage, long status) {
  fprintf(stderr, "%s failed (%ld)\n", stage, status);
  return 1;
}

static void log_event(const char *stage, xpc_object_t event) {
  char *description = xpc_copy_description(event);
  fprintf(stderr, "%s: %s\n", stage, description);
  free(description);
}

static xpc_connection_t create_named(const char *name, uint64_t flags) {
  create_named_fn create = (create_named_fn)dlsym(RTLD_DEFAULT, "xpc_connection_create_mach_service");
  if (!create) {
    fail("resolve xpc_connection_create_mach_service", 0);
    return NULL;
  }
  return create(name, NULL, flags);
}

static int echo(const char *name, pid_t expected_server, pid_t *server_pid, bool stop_provider) {
  xpc_connection_t connection;
  if (name) {
    connection = create_named(name, 0);
  } else {
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &port);
    if (kr != KERN_SUCCESS || !MACH_PORT_VALID(port)) return fail("read rendezvous port", kr);
    xpc_object_t pipe = xpc_pipe_create_from_port(port, 0);
    if (!pipe) return fail("create rendezvous pipe", 0);
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(request, "operation", "get-endpoint");
    xpc_object_t reply = NULL;
    int error = xpc_pipe_routine(pipe, request, &reply);
    xpc_release(request);
    xpc_release(pipe);
    if (error) return fail("request listener endpoint", error);
    if (!reply || xpc_get_type(reply) != XPC_TYPE_DICTIONARY) {
      return fail("decode rendezvous reply", 0);
    }
    connection = xpc_dictionary_create_connection(reply, "endpoint");
    xpc_release(reply);
  }
  if (!connection) return fail("create client connection", 0);
  get_peer_pid_fn get_peer_pid = (get_peer_pid_fn)dlsym(RTLD_DEFAULT, "xpc_connection_get_pid");
  if (!get_peer_pid) return fail("resolve xpc_connection_get_pid", 0);
  dispatch_semaphore_t disconnected = stop_provider ? dispatch_semaphore_create(0) : NULL;
  if (disconnected) dispatch_retain(disconnected);
  xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
    if (event == XPC_ERROR_CONNECTION_INVALID) {
      if (disconnected) {
        dispatch_semaphore_signal(disconnected);
        dispatch_release(disconnected);
      }
    } else if (event == XPC_ERROR_CONNECTION_INTERRUPTED) {
      if (disconnected) dispatch_semaphore_signal(disconnected);
    } else {
      log_event("client event", event);
    }
  });
  xpc_connection_resume(connection);

  const size_t length = (size_t)getpagesize();
  void *region = mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0);
  if (region == MAP_FAILED) {
    perror("mmap shared page");
    return 1;
  }
  xpc_object_t shared = xpc_shmem_create(region, length);
  if (!shared) return fail("create XPC shared page", 0);
  _Atomic uint32_t *request_word = region;
  _Atomic uint32_t *reply_word = (_Atomic uint32_t *)((char *)region + length) - 1;
  atomic_store_explicit(request_word, 41, memory_order_release);

  dispatch_semaphore_t completed = dispatch_semaphore_create(0);
  __block pid_t verified_server = 0;
  xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
  xpc_dictionary_set_int64(request, "value", 41);
  xpc_dictionary_set_int64(request, "client_pid", getpid());
  xpc_dictionary_set_value(request, "page", shared);
  xpc_release(shared);
  xpc_connection_send_message_with_reply(
      connection, request, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(xpc_object_t reply) {
    if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY) {
      pid_t peer_pid = (pid_t)xpc_dictionary_get_int64(reply, "server_pid");
      if (peer_pid > 0 && peer_pid != getpid() && peer_pid == get_peer_pid(connection) &&
          (!expected_server || peer_pid == expected_server) &&
          xpc_dictionary_get_int64(reply, "value") == 42 &&
          xpc_dictionary_get_int64(reply, "client_pid") == getpid() &&
          atomic_load_explicit(reply_word, memory_order_acquire) == 42) {
        verified_server = peer_pid;
      }
    }
    if (!verified_server) log_event("client reply", reply);
    dispatch_semaphore_signal(completed);
  });
  xpc_release(request);
  if (dispatch_semaphore_wait(completed, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC))) {
    return fail("wait for XPC reply", 0);
  }
  munmap(region, length);
  dispatch_release(completed);
  if (!verified_server) return fail("verify XPC reply and shared page", 0);
  *server_pid = verified_server;
  dprintf(STDOUT_FILENO, "echo client=%d server=%d value=42 shmem=%zu\n", getpid(), verified_server, length);

  if (stop_provider) {
    xpc_object_t stop = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(stop, "operation", "stop");
    xpc_connection_send_message(connection, stop);
    xpc_release(stop);
    if (dispatch_semaphore_wait(disconnected, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC))) {
      return fail("wait for provider disconnect", verified_server);
    }
    dprintf(STDOUT_FILENO, "provider disconnected pid=%d\n", verified_server);
  }
  xpc_connection_cancel(connection);
  xpc_release(connection);
  if (disconnected) dispatch_release(disconnected);
  return 0;
}

static int server(char *executable, char *name, bool provider) {
  dispatch_semaphore_t stopped = provider ? dispatch_semaphore_create(0) : NULL;
  get_peer_pid_fn get_peer_pid = (get_peer_pid_fn)dlsym(RTLD_DEFAULT, "xpc_connection_get_pid");
  if (!get_peer_pid) return fail("resolve xpc_connection_get_pid", 0);
  xpc_connection_t listener = name
      ? create_named(name, XPC_CONNECTION_MACH_SERVICE_LISTENER)
      : xpc_connection_create(NULL, NULL);
  if (!listener) return fail("create listener", 0);
  xpc_connection_set_event_handler(listener, ^(xpc_object_t peer) {
    if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) {
      log_event("listener event", peer);
      return;
    }
    xpc_connection_set_event_handler(peer, ^(xpc_object_t request) {
      if (xpc_get_type(request) != XPC_TYPE_DICTIONARY) return;
      const char *operation = xpc_dictionary_get_string(request, "operation");
      if (provider && operation && !strcmp(operation, "stop")) {
        dispatch_semaphore_signal(stopped);
        return;
      }
      pid_t client_pid = get_peer_pid(peer);
      if (client_pid == getpid() || client_pid != xpc_dictionary_get_int64(request, "client_pid")) {
        fprintf(stderr, "listener rejected peer pid=%d\n", client_pid);
        return;
      }
      xpc_object_t shared = xpc_dictionary_get_value(request, "page");
      void *region = NULL;
      size_t length = shared ? xpc_shmem_map(shared, &region) : 0;
      if (length != (size_t)getpagesize()) {
        if (length) munmap(region, length);
        fprintf(stderr, "listener failed to map XPC shared page (%zu bytes)\n", length);
        return;
      }
      _Atomic uint32_t *request_word = region;
      _Atomic uint32_t *reply_word = (_Atomic uint32_t *)((char *)region + length) - 1;
      uint32_t value = atomic_load_explicit(request_word, memory_order_acquire);
      if (value != xpc_dictionary_get_int64(request, "value")) {
        munmap(region, length);
        fprintf(stderr, "listener shared page read mismatch (%u)\n", value);
        return;
      }
      atomic_store_explicit(reply_word, value + 1, memory_order_release);
      munmap(region, length);
      xpc_object_t reply = xpc_dictionary_create_reply(request);
      if (!reply) return;
      xpc_dictionary_set_int64(reply, "value", xpc_dictionary_get_int64(request, "value") + 1);
      xpc_dictionary_set_int64(reply, "client_pid", client_pid);
      xpc_dictionary_set_int64(reply, "server_pid", getpid());
      xpc_connection_send_message(peer, reply);
      xpc_release(reply);
    });
    xpc_connection_resume(peer);
  });

  fprintf(stderr, "listener pid=%d activating %s\n", getpid(), name ? name : "anonymous");
  xpc_connection_resume(listener);

  if (provider) {
    dispatch_semaphore_wait(stopped, DISPATCH_TIME_FOREVER);
    xpc_connection_cancel(listener);
    xpc_release(listener);
    return 0;
  }

  posix_spawnattr_t attrs;
  int error = posix_spawnattr_init(&attrs);
  if (error) return fail("init spawn attributes", error);
  mach_port_t port = MACH_PORT_NULL;
  if (!name) {
    kern_return_t kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
    if (kr != KERN_SUCCESS) return fail("allocate rendezvous port", kr);
    kr = mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS) return fail("make rendezvous send right", kr);
    error = posix_spawnattr_setspecialport_np(&attrs, port, TASK_BOOTSTRAP_PORT);
    if (error) return fail("set child rendezvous port", error);
  }
  pid_t pid;
  char *args[] = {executable, "--client", name, NULL};
  error = posix_spawn(&pid, executable, NULL, &attrs, args, environ);
  posix_spawnattr_destroy(&attrs);
  if (error) return fail("spawn XPC client", error);
  if (!name) {
    xpc_object_t request = NULL;
    error = xpc_pipe_receive(port, &request);
    if (error) return fail("receive endpoint request", error);
    const char *operation = xpc_dictionary_get_string(request, "operation");
    if (!operation || strcmp(operation, "get-endpoint")) return fail("decode endpoint request", 0);
    xpc_object_t reply = xpc_dictionary_create_reply(request);
    xpc_release(request);
    if (!reply) return fail("create rendezvous reply", 0);
    xpc_endpoint_t endpoint = xpc_endpoint_create(listener);
    if (!endpoint) return fail("create listener endpoint", 0);
    xpc_dictionary_set_value(reply, "endpoint", endpoint);
    xpc_release(endpoint);
    error = xpc_pipe_routine_reply(reply);
    xpc_release(reply);
    if (error) return fail("send listener endpoint", error);
  }
  int status;
  if (waitpid(pid, &status, 0) < 0) {
    perror("waitpid");
    return 1;
  }
  xpc_connection_cancel(listener);
  xpc_release(listener);
  if (WIFSIGNALED(status)) return fail("client signal", WTERMSIG(status));
  if (!WIFEXITED(status) || WEXITSTATUS(status)) return fail("client exit status", status);
  dprintf(STDOUT_FILENO, "PASS %s parent=%d child=%d\n", name ? "named" : "endpoint", getpid(), pid);
  return 0;
}

static int concurrent_client(const char *name, int start, int result) {
  char ready;
  if (read(start, &ready, 1) != 1) return fail("read concurrent start signal", 0);
  close(start);
  pid_t server_pid;
  if (echo(name, 0, &server_pid, false)) return 1;
  if (write(result, &server_pid, sizeof server_pid) != sizeof server_pid) {
    return fail("report concurrent provider PID", 0);
  }
  return 0;
}

static int concurrent_lookup(char *executable, char *name) {
  int start[2], result[2];
  if (pipe(start) || pipe(result)) {
    perror("pipe");
    return 1;
  }
  char start_arg[16], result_arg[16];
  snprintf(start_arg, sizeof start_arg, "%d", start[0]);
  snprintf(result_arg, sizeof result_arg, "%d", result[1]);
  char *args[] = {executable, "--concurrent-client", name, start_arg, result_arg, NULL};
  posix_spawn_file_actions_t actions;
  int error = posix_spawn_file_actions_init(&actions);
  if (error) return fail("init concurrent spawn actions", error);
  error = posix_spawn_file_actions_addclose(&actions, start[1]);
  if (!error) error = posix_spawn_file_actions_addclose(&actions, result[0]);
  if (error) return fail("configure concurrent spawn actions", error);
  pid_t clients[2];
  for (size_t i = 0; i < 2; ++i) {
    error = posix_spawn(&clients[i], executable, &actions, NULL, args, environ);
    if (error) return fail("spawn concurrent XPC client", error);
  }
  posix_spawn_file_actions_destroy(&actions);
  close(start[0]);
  close(result[1]);
  if (write(start[1], "++", 2) != 2) return fail("release concurrent clients", 0);
  close(start[1]);

  pid_t servers[2];
  for (size_t i = 0; i < 2; ++i) {
    if (read(result[0], &servers[i], sizeof servers[i]) != sizeof servers[i]) {
      return fail("read concurrent provider PID", 0);
    }
  }
  close(result[0]);
  for (size_t i = 0; i < 2; ++i) {
    int status;
    if (waitpid(clients[i], &status, 0) != clients[i] || !WIFEXITED(status) || WEXITSTATUS(status)) {
      return fail("concurrent client exit", clients[i]);
    }
  }
  if (servers[0] != servers[1]) return fail("concurrent provider PID mismatch", servers[1]);
  dprintf(STDOUT_FILENO, "PASS concurrent provider=%d clients=%d,%d\n",
          servers[0], clients[0], clients[1]);
  return 0;
}

int main(int argc, char **argv) {
  alarm(25);
  if (argc >= 2 && argc <= 3 && !strcmp(argv[1], "--client")) {
    pid_t server_pid;
    return echo(argc == 3 ? argv[2] : NULL, getppid(), &server_pid, false);
  }
  if (argc == 2 && !strcmp(argv[1], "endpoint")) return server(argv[0], NULL, false);
  if (argc == 3 && !strcmp(argv[1], "named")) return server(argv[0], argv[2], false);
  if (argc == 5 && !strcmp(argv[1], "--concurrent-client")) {
    return concurrent_client(argv[2], atoi(argv[3]), atoi(argv[4]));
  }
  if (argc == 3 && !strcmp(argv[1], "concurrent")) return concurrent_lookup(argv[0], argv[2]);
  if (argc == 3 && !strcmp(argv[1], "restart")) {
    pid_t first, second;
    if (echo(argv[2], 0, &first, true) || echo(argv[2], 0, &second, true)) return 1;
    if (first == second) return fail("provider did not restart", first);
    dprintf(STDOUT_FILENO, "PASS restart first=%d second=%d\n", first, second);
    return 0;
  }
  if (argc == 2) return server(argv[0], argv[1], true);
  fprintf(stderr, "usage: %s endpoint | named SERVICE | restart SERVICE | concurrent SERVICE | SERVICE\n", argv[0]);
  return 2;
}

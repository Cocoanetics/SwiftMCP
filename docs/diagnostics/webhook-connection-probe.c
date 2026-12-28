// Drives libcurl the way FoundationNetworking's _MultiHandle does (socket callback, timer callback,
// CLOSESOCKETFUNCTION, socket_action with bitmask 0, easy handle removed after its DONE message) and
// counts sockets that libcurl closes while it still has them registered for polling.
#include <curl/curl.h>
#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <netinet/tcp.h>
#include <signal.h>
#define MAXFD 4096
static int delayUs, jitterUs, closing;
static int what[MAXFD], closedEarly[MAXFD];
static long early, removeAfterClose, closes, opened, failed, answered;
static double due = -1;
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static int onSocket(CURL *e, curl_socket_t s, int w, void *u, void *p) {
	if (w == CURL_POLL_REMOVE) { if (closedEarly[s]) { removeAfterClose++; closedEarly[s] = 0; } what[s] = 0; }
	else what[s] = w;
	return 0;
}
static int onClose(void *c, curl_socket_t s) {
	closes++;
	if (what[s]) { early++; closedEarly[s] = 1; what[s] = 0; }
	struct linger g = { 1, 0 }; setsockopt(s, SOL_SOCKET, SO_LINGER, &g, sizeof g);
	return close(s);
}
static curl_socket_t onOpen(void *c, curlsocktype t, struct curl_sockaddr *a) {
	int s = socket(a->family, a->socktype, a->protocol); opened++; closedEarly[s] = 0; what[s] = 0; return s;
}
static int onTimer(CURLM *m, long ms, void *u) { due = ms < 0 ? -1 : now() + ms; return 0; }
static size_t sink(char *p, size_t a, size_t b, void *u) { return a * b; }
// Frame complete requests, retain surplus bytes, and finish partial writes.
static void *serve(void *arg) {
 int s = (int)(long)arg, one = 1; char b[16384]; size_t used = 0;
 setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
 for (;;) {
  ssize_t n = recv(s, b + used, sizeof(b) - used - 1, 0);
  if (n <= 0) break;
  used += n; b[used] = 0;
  char *head;
  while ((head = strstr(b, "\r\n\r\n"))) {
   size_t length = head + 4 - b; char *cl = strcasestr(b, "Content-Length:");
   if (cl && cl < head) length += strtoul(cl + 15, 0, 10);
   if (used < length) break;
   if (delayUs) usleep(delayUs + (jitterUs ? arc4random_uniform(jitterUs) : 0));
   const char *r = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
   size_t sent = 0, total = strlen(r);
   while (sent < total) { ssize_t k = send(s,r+sent,total-sent,0); if(k<=0) goto done; sent += k; }
   memmove(b,b+length,used-length); used -= length; b[used]=0;
  }
  if (used == sizeof(b)-1) break;
 }
 done: close(s); return NULL;
}
static void *acceptor(void *arg) { int l = (int)(long)arg; for (;;) { int s = accept(l, 0, 0); pthread_t t; if (s < 0) return 0; pthread_create(&t, 0, serve, (void *)(long)s); pthread_detach(t); } }
static int active;
static CURLM *multi;
static int ports[64], origins=1, redirect; static struct curl_slist *hdr; static long redirected;
static void pick(char *o,const char *path){ snprintf(o,64,"http://127.0.0.1:%d/%s",ports[arc4random_uniform(origins)],path); }
static void add(const char *path) {
	char u[64]; pick(u, path);
	CURL *e = curl_easy_init();
	curl_easy_setopt(e, CURLOPT_URL, u);
	curl_easy_setopt(e, CURLOPT_WRITEFUNCTION, sink);
	if (hdr) { curl_easy_setopt(e, CURLOPT_HTTPHEADER, hdr);
 curl_easy_setopt(e, CURLOPT_POSTFIELDS, "webhook"); } 
 curl_easy_setopt(e, CURLOPT_TIMEOUT_MS, 10000L);
	if (redirect && !*path) curl_easy_setopt(e, CURLOPT_PRIVATE, (void*)1);
	curl_easy_setopt(e, CURLOPT_NOPROXY, "*");
	curl_easy_setopt(e, CURLOPT_OPENSOCKETFUNCTION, onOpen);
	curl_easy_setopt(e, CURLOPT_CLOSESOCKETFUNCTION, onClose);
	curl_multi_add_handle(multi, e); active++;
}
static void act(curl_socket_t s) {
	int running, left; CURLMsg *m;
	curl_multi_socket_action(multi, s, 0, &running);
	while ((m = curl_multi_info_read(multi, &left))) {
		CURL *e = m->easy_handle; int m_failed = m->data.result != 0;
		if (m->data.result) { if (!failed++) fprintf(stderr, "first failure: %s\n", curl_easy_strerror(m->data.result)); } else answered++;
		curl_multi_remove_handle(multi, e);
		void *again = 0; curl_easy_getinfo(e, CURLINFO_PRIVATE, &again);
		if (again && !m_failed) { char u[64]; pick(u, ""); curl_easy_setopt(e, CURLOPT_PRIVATE, (void*)0); curl_easy_setopt(e, CURLOPT_URL, u); redirected++; curl_multi_add_handle(multi, e); continue; }
		curl_easy_cleanup(e); active--;
	}
}
static void loop(int until) {
	while (active > until) {
		struct pollfd p[256]; int n = 0;
		for (int i = 0; i < MAXFD && n < 256; i++) if (what[i]) p[n++] = (struct pollfd){ i, (what[i] & 1 ? POLLIN : 0) | (what[i] & 2 ? POLLOUT : 0), 0 };
		double w = due < 0 ? 1000 : due - now(); if (w < 0) w = 0;
		poll(p, n, (int)(w + 0.999));
		for (int i = 0; i < n; i++) if (p[i].revents && what[p[i].fd]) act(p[i].fd);
		if (due >= 0 && now() >= due) { due = -1; act(CURL_SOCKET_TIMEOUT); }
	}
}
// probe <connections per host> <requests at once> <rounds> <open streams>
int main(int c, char **v) {
	long limit = atol(v[1]); int each = atoi(v[2]), rounds = atoi(v[3]), streams = atoi(v[4]);
	signal(SIGPIPE, SIG_IGN);
	if (c > 5) origins = atoi(v[5]); if (c > 6) closing = atoi(v[6]); if (c > 7) redirect = atoi(v[7]); if (c > 8) delayUs = atoi(v[8]); if (c > 9) jitterUs = atoi(v[9]);
	for (int i = 0; i < origins; i++) {
		int l = socket(AF_INET, SOCK_STREAM, 0); struct sockaddr_in a = { .sin_family = AF_INET }; socklen_t n = sizeof a;
		a.sin_addr.s_addr = htonl(INADDR_LOOPBACK); bind(l, (void *)&a, n); getsockname(l, (void *)&a, &n); listen(l, 200);
		ports[i] = ntohs(a.sin_port); pthread_t t; pthread_create(&t, 0, acceptor, (void *)(long)l);
	}
	if (closing) hdr = curl_slist_append(0, "Connection: close");
	curl_global_init(CURL_GLOBAL_ALL); multi = curl_multi_init();
	curl_multi_setopt(multi, CURLMOPT_SOCKETFUNCTION, onSocket);
	curl_multi_setopt(multi, CURLMOPT_TIMERFUNCTION, onTimer);
	curl_multi_setopt(multi, CURLMOPT_MAX_HOST_CONNECTIONS, limit);
	curl_multi_setopt(multi, CURLMOPT_PIPELINING, 2L);
	for (int i = 0; i < streams; i++) add("stream");
	for (int r = 0; r < rounds; r++) { for (int i = 0; i < each; i++) add(""); loop(streams); }
	printf("curl %s limit %ld, %d at once, %d rounds, %d streams: answered %ld failed %ld opened %ld closed %ld | closed while registered %ld, REMOVE after close %ld\n",
		curl_version_info(CURLVERSION_NOW)->version, limit, each, rounds, streams, answered, failed, opened, closes, early, removeAfterClose);
	return 0;
}

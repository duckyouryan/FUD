/**
 *  Copyright (C) 2011-2012  Juho Vähä-Herttua
 *
 *  This library is free software; you can redistribute it and/or
 *  modify it under the terms of the GNU Lesser General Public
 *  License as published by the Free Software Foundation; either
 *  version 2.1 of the License, or (at your option) any later version.
 *
 *  This library is distributed in the hope that it will be useful,
 *  but WITHOUT ANY WARRANTY; without even the implied warranty of
 *  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 *  Lesser General Public License for more details.
 *
 *===================================================================
 * modified by fduncanh 2022-2026
 */

#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <assert.h>
#include <stdbool.h>
#include <errno.h>

#include "httpd.h"
#include "netutils.h"
#include "http_request.h"
#include "compat.h"
#include "logger.h"
#include "utils.h"

static const char *typename[] = {
    [CONNECTION_TYPE_UNKNOWN] = "Unknown",
    [CONNECTION_TYPE_RAOP]    = "RAOP",
    [CONNECTION_TYPE_AIRPLAY] = "AirPlay",
    [CONNECTION_TYPE_PTTH]    = "AirPlay (reversed)",
    [CONNECTION_TYPE_HLS]     = "HLS"
};

struct http_connection_s {
    int connected;
    int socket_fd;
    void *user_data;
    connection_type_t type;
    http_request_t *request;
    int pending_remove;
};
typedef struct http_connection_s http_connection_t;

struct httpd_s {
    logger_t *logger;
    httpd_callbacks_t callbacks;
    int max_connections;
    int open_connections;
    http_connection_t *connections;
    char nohold;

    /* These variables only edited mutex locked */
    int running;
    int joined;
    thread_handle_t thread;
    mutex_handle_t run_mutex;

    /* Server fds for accepting connections */
    int server_fd4;
    int server_fd6;
};

const char *
httpd_get_connection_typename (connection_type_t type) {
  return typename[type];
}

int
httpd_get_connection_socket (httpd_t *httpd, void *user_data) {
    for (int i = 0; i < httpd->max_connections; i++) {
        http_connection_t *connection = &httpd->connections[i];
	if (!connection->connected) {
            continue;
        }
        if (connection->user_data == user_data) {
            return connection->socket_fd;
        }
    }
    return -1;
}

int
httpd_set_connection_type (httpd_t *httpd, void *user_data, connection_type_t type) {
    for (int i = 0; i < httpd->max_connections; i++) {
        http_connection_t *connection = &httpd->connections[i];
	if (!connection->connected) {
            continue;
        }
        if (connection->user_data == user_data) {
            connection->type = type;
            return i;
        }
    }
    return -1;
}
  
int
httpd_count_connection_type (httpd_t *httpd, connection_type_t type) {
    int count = 0;
    for (int i = 0; i < httpd->max_connections; i++) {
        http_connection_t *connection = &httpd->connections[i];
        if (!connection->connected) {
            continue;
        }
        if (connection->type == type) {
            count++;
        }
    }
    return count;
}

int
httpd_get_connection_socket_by_type (httpd_t *httpd, connection_type_t type, int instance){
    int count = 0;
    for (int i = 0; i < httpd->max_connections; i++) {
        http_connection_t *connection = &httpd->connections[i];
        if (!connection->connected) {
            continue;
        }
        if (connection->type == type) {
            count++;
            if (count == instance) {
                return connection->socket_fd;
            }
        }
    }
    return 0;
}

void *
httpd_get_connection_by_type (httpd_t *httpd, connection_type_t type, int instance){
    int count = 0;
    for (int i = 0; i < httpd->max_connections; i++) {
        http_connection_t *connection = &httpd->connections[i];
        if (!connection->connected) {
            continue;
        }
        if (connection->type == type) {
            count++;
            if (count == instance) {
                return connection->user_data;
            }
        }
    }
    return NULL;
}

#define MAX_CONNECTIONS 12  /* value used in AppleTV 3*/
httpd_t *
httpd_init(logger_t *logger, httpd_callbacks_t *callbacks, int nohold)
{
    httpd_t *httpd;
    assert(logger);
    assert(callbacks);

    /* Allocate the httpd_t structure */
    httpd = calloc(1, sizeof(httpd_t));
    if (!httpd) {
        return NULL;
    }

    httpd->nohold = (nohold ? 1 : 0);
    httpd->max_connections = MAX_CONNECTIONS;  
    httpd->connections = calloc(httpd->max_connections, sizeof(http_connection_t));
    if (!httpd->connections) {
        free(httpd);
        return NULL;
    }
    for (int i = 0; i < httpd->max_connections; i++) {
        httpd->connections[i].connected = 0;
        httpd->connections[i].socket_fd = -1;
        httpd->connections[i].user_data = NULL;
        httpd->connections[i].type = CONNECTION_TYPE_UNKNOWN;
        httpd->connections[i].request = NULL;
        httpd->connections[i].pending_remove = 0;
    }

    /* Use the logger provided */
    if (!logger) {
        fprintf(stderr, "[HTTPD] httpd_init: logger is NULL!\n");
    }
    httpd->logger = logger;

    /* Save callback pointers */
    memcpy(&httpd->callbacks, callbacks, sizeof(httpd_callbacks_t));

    /* Initial status joined */
    httpd->running = 0;
    httpd->joined = 1;

    return httpd;
}

void
httpd_destroy(httpd_t *httpd)
{
    if (httpd) {
        httpd_stop(httpd);
        free(httpd->connections);
        free(httpd);
    }
}

static void
httpd_remove_connection(httpd_t *httpd, http_connection_t *connection, int sock_err)
{
    int socket_fd = connection->socket_fd;
    if (sock_err) {
        logger_log(httpd->logger, LOGGER_ERR, "httpd: recv error %d on socket %d: %s",
                   sock_err, socket_fd, SOCKET_ERROR_STRING(sock_err));
    }
    if (connection->pending_remove) {
        logger_log(httpd->logger, LOGGER_DEBUG, "connection removal was requested");
        connection->pending_remove = 0;
    }
    if (connection->request) {
        http_request_destroy(connection->request);
        connection->request = NULL;
    }
    logger_log(httpd->logger, LOGGER_DEBUG, "removing connection type %s socket %d conn %p", typename[connection->type],
               socket_fd, connection->user_data);
    if (connection->user_data) {
        httpd->callbacks.conn_destroy(connection->user_data);
        connection->user_data = NULL;
    }
    if (socket_fd != -1) {
        if (!sock_err) {
            shutdown(socket_fd, SHUT_WR);
        }
        int ret = CLOSESOCKET(socket_fd);
        connection->socket_fd = -1;
        if (ret == -1) {
            logger_log(httpd->logger, LOGGER_ERR, "httpd error in CLOSESOCKET: %d %s", errno, SOCKET_ERROR_STRING(errno));
        } else {
            logger_log(httpd->logger, LOGGER_INFO, "Connection closed on socket %d", socket_fd);
        }
    }
    if (connection->connected) {
        connection->connected = 0;
        httpd->open_connections--;
    }
    connection->type = CONNECTION_TYPE_UNKNOWN;
}

static int
httpd_add_connection(httpd_t *httpd, int fd, unsigned char *local, int local_len, unsigned char *remote,
                     int remote_len, unsigned int zone_id)
{
    void *user_data;
    int i;

    fprintf(stderr, "[httpd_add_connection] called: httpd=%p fd=%d local_len=%d remote_len=%d\n", httpd, fd, local_len, remote_len);
    fflush(stderr);

    for (i=0; i<httpd->max_connections; i++) {
        if (!httpd->connections[i].connected) {
            break;
        }
    }
    if (i == httpd->max_connections) {
        /* This code should never be reached, we do not select server_fds when full */
        logger_log(httpd->logger, LOGGER_INFO, "Max connections reached");
        return -1;
    }
    fprintf(stderr, "[httpd_add_connection] calling conn_init\n");
    fflush(stderr);
    user_data = httpd->callbacks.conn_init(httpd->callbacks.opaque, local, local_len, remote, remote_len, zone_id);
    fprintf(stderr, "[httpd_add_connection] conn_init returned: %p\n", user_data);
    fflush(stderr);
    if (!user_data) {
        logger_log(httpd->logger, LOGGER_ERR, "Error initializing HTTP request handler");
        return -1;
    }

    httpd->open_connections++;
    httpd->connections[i].socket_fd = fd;
    httpd->connections[i].connected = 1;
    httpd->connections[i].user_data = user_data;
    httpd->connections[i].pending_remove = 0;
    httpd->connections[i].type = CONNECTION_TYPE_UNKNOWN;   //should not be necessary ...
    return 0;
}

static int
httpd_accept_connection(httpd_t *httpd, int server_fd, int is_ipv6)
{
    struct sockaddr_storage remote_saddr;
    socklen_t remote_saddrlen;
    struct sockaddr_storage local_saddr;
    socklen_t local_saddrlen;
    unsigned char *local, *remote;
    unsigned short port;
    unsigned int local_zone_id, remote_zone_id;
    int local_len, remote_len;
    int ret, fd;

    fprintf(stderr, "[httpd_accept_connection] called: httpd=%p server_fd=%d is_ipv6=%d\n", httpd, server_fd, is_ipv6);
    fflush(stderr);

    remote_saddrlen = sizeof(remote_saddr);
    fd = accept(server_fd, (struct sockaddr *)&remote_saddr, &remote_saddrlen);
    if (fd == -1) {
        int sock_err = SOCKET_GET_ERROR();
        fprintf(stderr, "[httpd_accept_connection] accept error: %d\n", sock_err);
        fflush(stderr);
        logger_log(httpd->logger, LOGGER_ERR, "httpd: error in accept: %d %s",
                   sock_err, SOCKET_ERROR_STRING(sock_err));
        /* EBADF/ENOTSOCK mean the LISTEN socket itself is gone - iOS
         * reclaims a suspended app's sockets. No accept will ever succeed
         * again, so this is fatal for the thread, not a transient error. */
        if (sock_err == EBADF || sock_err == ENOTSOCK) {
            return -2;
        }
        return -1;
    }
    fprintf(stderr, "[httpd_accept_connection] accepted fd=%d\n", fd);
    fflush(stderr);

    local_saddrlen = sizeof(local_saddr);
    ret = getsockname(fd, (struct sockaddr *)&local_saddr, &local_saddrlen);
    if (ret == -1) {
        fprintf(stderr, "[httpd_accept_connection] getsockname failed\n");
        fflush(stderr);
        shutdown(fd, SHUT_RDWR);
        CLOSESOCKET(fd);
        return 0;
    }

    local = netutils_get_address(&local_saddr, &local_len, &local_zone_id, &port);   
    fprintf(stderr, "[httpd_accept_connection] local address: len=%d zone_id=%u port=%u local=%p\n", local_len, local_zone_id, port, local);
    fflush(stderr);
    if (!local) {
        fprintf(stderr, "[httpd_accept_connection] ERROR: local address is NULL\n");
        fflush(stderr);
        shutdown(fd, SHUT_RDWR);
        CLOSESOCKET(fd);
        return 0;
    }
    fprintf(stderr, "[httpd_accept_connection] calling logger_log\n");
    fflush(stderr);
    logger_log(httpd->logger, LOGGER_INFO, "Accepted %s client on socket %d, port %u",
               (is_ipv6 ? "IPv6"  : "IPv4"), fd, port);
    fprintf(stderr, "[httpd_accept_connection] logger_log done\n");
    fflush(stderr);
    remote = netutils_get_address(&remote_saddr, &remote_len, &remote_zone_id, NULL);
    fprintf(stderr, "[httpd_accept_connection] remote address: len=%d zone_id=%u remote=%p\n", remote_len, remote_zone_id, remote);
    fflush(stderr);
    if (!remote) {
        fprintf(stderr, "[httpd_accept_connection] ERROR: remote address is NULL\n");
        fflush(stderr);
        shutdown(fd, SHUT_RDWR);
        CLOSESOCKET(fd);
        return 0;
    }
    
    // Copy addresses to heap to prevent stack corruption
    unsigned char *local_copy = malloc(local_len);
    unsigned char *remote_copy = malloc(remote_len);
    if (!local_copy || !remote_copy) {
        fprintf(stderr, "[httpd_accept_connection] ERROR: malloc failed\n");
        fflush(stderr);
        free(local_copy);
        free(remote_copy);
        shutdown(fd, SHUT_RDWR);
        CLOSESOCKET(fd);
        return 0;
    }
    memcpy(local_copy, local, local_len);
    memcpy(remote_copy, remote, remote_len);
    fprintf(stderr, "[httpd_accept_connection] copied addresses: local_copy=%p remote_copy=%p\n", local_copy, remote_copy);
    fflush(stderr);

    // is it correct that ipv6 link-local local and remote zone id should be the same, as asserted below? 
    if (local_zone_id != remote_zone_id) {
        logger_log(httpd->logger, LOGGER_INFO, "ipv6 zone_id mismatch: local_zone_id = %u, remote_zone_id = %u",
		   local_zone_id, remote_zone_id);
    }      
    assert (local_zone_id == remote_zone_id);

    ret = httpd_add_connection(httpd, fd, local_copy, local_len, remote_copy, remote_len, local_zone_id);
    fprintf(stderr, "[httpd_accept_connection] httpd_add_connection returned: %d\n", ret);
    fflush(stderr);
    if (ret == -1) {
        free(local_copy);
        free(remote_copy);
        shutdown(fd, SHUT_RDWR);
        CLOSESOCKET(fd);
        return 0;
    }
    return 1;
}

bool
httpd_nohold(httpd_t *httpd) {
    return (httpd->nohold ? true: false);
}

void
httpd_remove_known_connections(httpd_t *httpd) {
    for (int i = 0; i < httpd->max_connections; i++) {
        http_connection_t *connection = &httpd->connections[i];
        if (!connection->connected || connection->type == CONNECTION_TYPE_UNKNOWN) {
            continue;
        }
        connection->pending_remove = 1;
    }
}

void
httpd_remove_connections_by_type(httpd_t *httpd, connection_type_t type) {
    for (int i = 0; i < httpd->max_connections; i++) {
        http_connection_t *connection = &httpd->connections[i];
        if (!connection->connected || connection->type != type) {
            continue;
        }
        connection->pending_remove = 1;
    }
}

static THREAD_RETVAL
httpd_thread(void *arg)
{
    httpd_t *httpd = arg;
    char http[] = "HTTP/1.1";
    char event[] = "EVENT/1.0";
    char buffer[1024];

    bool logger_debug = (logger_get_level(httpd->logger) >= LOGGER_DEBUG);
    assert(httpd);
    /* Set when a LISTEN socket died underneath us (iOS reclaims a suspended
     * app's sockets): the thread exits and the app layer is told to rebuild
     * the server. A dead listen fd never comes back, unlike a transient
     * accept failure (EMFILE & co). */
    bool listener_dead = false;

    while (1) {
        fd_set rfds;
        struct timeval tv;
        int nfds = 0;
        int nfds_set = 0;

        MUTEX_LOCK(httpd->run_mutex);
        if (!httpd->running) {
            MUTEX_UNLOCK(httpd->run_mutex);
            break;
        }
        MUTEX_UNLOCK(httpd->run_mutex);

        /* Set timeout value to 5ms */
        tv.tv_sec = 1;
        tv.tv_usec = 5000;

        /* Get the correct nfds value and set rfds */
        FD_ZERO(&rfds);
        if (httpd->open_connections < httpd->max_connections) {
            if (httpd->server_fd4 != -1) {
                FD_SET(httpd->server_fd4, &rfds);
                if (nfds <= httpd->server_fd4) {
                    nfds = httpd->server_fd4+1;
                }
            }
            if (httpd->server_fd6 != -1) {
                FD_SET(httpd->server_fd6, &rfds);
                if (nfds <= httpd->server_fd6) {
                    nfds = httpd->server_fd6+1;
                }
            }
        }
        for (int i = 0; i < httpd->max_connections; i++) {
            int socket_fd;
            if (!httpd->connections[i].connected) {
                continue;
            }
            if (httpd->connections[i].pending_remove) {
                httpd_remove_connection(httpd, &httpd->connections[i], 0);
                continue;
            }
            socket_fd = httpd->connections[i].socket_fd;
            FD_SET(socket_fd, &rfds);
            if (nfds <= socket_fd) {
                nfds = socket_fd+1;
            }
        }

        nfds_set = select(nfds, &rfds, NULL, NULL, &tv);
        if (nfds_set == 0) {
            /* Timeout happened */
            continue;
        } else if (nfds_set == -1) {
            int sock_err = SOCKET_GET_ERROR();
            logger_log(httpd->logger, LOGGER_ERR,
                       "httpd error in select: %d %s", sock_err, SOCKET_ERROR_STRING(sock_err));
            if (sock_err == EBADF || sock_err == ENOTSOCK) {
                listener_dead = true;
            }
            break;
        }

        if (httpd->open_connections < httpd->max_connections &&
            httpd->server_fd4 != -1 && FD_ISSET(httpd->server_fd4, &rfds)) {
            int ret = httpd_accept_connection(httpd, httpd->server_fd4, 0);
            if (ret == -2) {
                logger_log(httpd->logger, LOGGER_ERR, "httpd listen socket (ipv4) is dead");
                listener_dead = true;
                break;
            } else if (ret == -1) {
                /* Transient accept failure (EMFILE & co): keep serving. */
                continue;
            } else if (ret == 0) {
                continue;
            }
        }
        if (httpd->open_connections < httpd->max_connections &&
            httpd->server_fd6 != -1 && FD_ISSET(httpd->server_fd6, &rfds)) {
            int ret = httpd_accept_connection(httpd, httpd->server_fd6, 1);
            if (ret == -2) {
                logger_log(httpd->logger, LOGGER_ERR, "httpd listen socket (ipv6) is dead");
                listener_dead = true;
                break;
            } else if (ret == -1) {
                continue;
            } else if (ret == 0) {
                continue;
            }
        }
        for (int i = 0; i < httpd->max_connections; i++) {
            int recv_datalen = 0;
            int new_request = 0;
            http_connection_t *connection = &httpd->connections[i];

            if (!connection->connected) {
                continue;
            }
            if (!FD_ISSET(connection->socket_fd, &rfds)) {
                continue;
            }

            /* If not in the middle of request, allocate one */
            if (!connection->request) {
                connection->request = http_request_init();
                assert(connection->request);
                new_request = 1;
                if (connection->type == CONNECTION_TYPE_PTTH) {
                    http_request_is_reverse(connection->request);
                }
                logger_log(httpd->logger, LOGGER_DEBUG, "new request, connection %d, socket %d type %s",
                           i, connection->socket_fd, typename [connection->type]);
            } else {
                new_request = 0;
            }

            logger_log(httpd->logger, LOGGER_DEBUG, "httpd receiving on socket %d, connection %d",
                       connection->socket_fd, i);
            if (logger_debug) {
                logger_log(httpd->logger, LOGGER_DEBUG,"\nhttpd: current connections:");
                for (int i = 0; i < httpd->max_connections; i++) {
                    http_connection_t *connection = &httpd->connections[i];
                    if (!connection->connected || !connection->socket_fd) {
                        continue;
                    }
                    if (!FD_ISSET(connection->socket_fd, &rfds)) {
                        logger_log(httpd->logger, LOGGER_DEBUG, "connection %d type %d socket %d  conn %p %s", i,
                                   connection->type, connection->socket_fd,
                                   connection->user_data, typename [connection->type]);
                    } else {
                        logger_log(httpd->logger, LOGGER_DEBUG, "connection %d type %d socket %d  conn %p %s ACTIVE CONNECTION",
                                   i, connection->type, connection->socket_fd, connection->user_data, typename [connection->type]);
                    }
                }
                logger_log(httpd->logger, LOGGER_DEBUG, " ");
            }
            /* reverse-http responses from the client must not be sent to the llhttp parser:
             * such messages start with "HTTP/1.1" (or sometimes with "EVENT/1.0")  */
            if (new_request) {
                int readstart = 0;
                new_request = 0;
                while (readstart < 8) {
                    int ret = recv(connection->socket_fd, buffer + readstart, sizeof(buffer) - readstart, 0);
                    if (ret == 0) {
                        logger_log(httpd->logger, LOGGER_DEBUG, "client closed connection on socket %d",
                                   connection->socket_fd);
                        httpd_remove_connection(httpd, connection, 0);
                        break;
                    } else if (ret == -1) {
                        if (errno == SOCKET_ERRORNAME(EAGAIN) || errno == SOCKET_ERRORNAME(EWOULDBLOCK) || errno == SOCKET_ERRORNAME(EINTR)) {
                            continue;
                        } else {
                            httpd_remove_connection(httpd, connection, SOCKET_GET_ERROR());
                            break;
                        }
                    } else {
                        readstart += ret;
                        recv_datalen = readstart;
                    }
                }
                if (connection->socket_fd == -1) {
                    /* connection was removed */
                    continue;
                }
                if (!memcmp(buffer, http, 8) || !memcmp(buffer, event, 8)) {
                    http_request_set_reverse(connection->request);  
                }
            } else {
                int ret = recv(connection->socket_fd, buffer, sizeof(buffer), 0);
                if (ret == 0) {
                    httpd_remove_connection(httpd, connection, 0);
                    continue;
                } else if (ret == -1) {
                    if (errno == SOCKET_ERRORNAME(EAGAIN) || errno == SOCKET_ERRORNAME(EWOULDBLOCK) || errno == SOCKET_ERRORNAME(EINTR)) {
                        continue;
                    } else {
                        httpd_remove_connection(httpd, connection, SOCKET_GET_ERROR());
                        continue;
                    }
                } else {
                    recv_datalen = ret;
                }
            }
            if (http_request_is_reverse(connection->request)) {
                /* this is a response from the client to a
                 * GET /event reverse HTTP request from the server */
                if (recv_datalen && logger_debug) {
                    buffer[recv_datalen] = '\0';
                    logger_log(httpd->logger, LOGGER_INFO, "<<<< received response from client"
                               " (reversed HTTP = \"PTTH/1.0\") connection"
                               " on socket %d:\n%s\n", connection->socket_fd, buffer);
                }
                if (recv_datalen == 0) {
                    httpd_remove_connection(httpd, connection, 0);
                }
                continue;
            }

            /* Parse HTTP request from data read from connection */
            http_request_add_data(connection->request, buffer, recv_datalen);
            if (http_request_has_error(connection->request)) {
                char *data = utils_data_to_text((const char *) buffer, recv_datalen);
                logger_log(httpd->logger, LOGGER_ERR, "httpd error in parsing: %s\n%s\n%s",
                           http_request_get_error_name(connection->request),
                           http_request_get_error_description(connection->request),
                           data);
                free (data);
                httpd_remove_connection(httpd, connection, 0);
                continue;
            }

            /* If request is finished, process and deallocate */
            if (http_request_is_complete(connection->request)) {
                http_response_t *response = NULL;
                fprintf(stderr, "[httpd_thread] request complete on socket %d\n", connection->socket_fd);
                fflush(stderr);
                // Callback the received data to raop
                if (logger_debug) {
                    const char *method = http_request_get_method(connection->request);
                    const char *url = http_request_get_url(connection->request);
                    const char *protocol = http_request_get_protocol(connection->request);
                    logger_log(httpd->logger, LOGGER_INFO, "httpd request received on socket %d, "
                               "connection %d, method = %s, url = %s, protocol = %s",
                               connection->socket_fd, i, method, url, protocol);
                }
                fprintf(stderr, "[httpd_thread] calling conn_request\n");
                fflush(stderr);
                httpd->callbacks.conn_request(connection->user_data, connection->request, &response);
                fprintf(stderr, "[httpd_thread] conn_request done\n");
                fflush(stderr);
                http_request_destroy(connection->request);
                connection->request = NULL;

                if (response) {
                    const char *data;
                    int datalen;
                    int written;
                    int ret;

                    /* Get response data and datalen */
                    data = http_response_get_data(response, &datalen);

                    written = 0;
                    while (written < datalen) {
                        ret = send(connection->socket_fd, data+written, datalen-written, 0);
                        if (ret == -1) {
                            logger_log(httpd->logger, LOGGER_ERR, "httpd error in sending data");
                            break;
                        }
                        written += ret;
                    }

                    if (http_response_get_disconnect(response)) {
                        logger_log(httpd->logger, LOGGER_INFO, "Disconnecting on software request");
                        httpd_remove_connection(httpd, connection, 0);
                    }
                } else {
                    logger_log(httpd->logger, LOGGER_WARNING, "httpd didn't get response");
                }
                http_response_destroy(response);
            } else {
                logger_log(httpd->logger, LOGGER_DEBUG, "Request not complete, waiting for more data...");
            }
        }
    }

    /* Remove all connections that are still connected */
    for (int i = 0; i < httpd->max_connections; i++) {
        http_connection_t *connection = &httpd->connections[i];

        if (!connection->connected) {
            continue;
        }
        logger_log(httpd->logger, LOGGER_INFO, "Removing connection for socket %d", connection->socket_fd);
        httpd_remove_connection(httpd, connection, 0);
    }

    /* Close server sockets since they are not used any more. On the
     * listener-dead path the OS already reclaimed them, and closing an fd
     * number that may have been reused since would close someone else's
     * socket - so skip closing there. */
    if (!listener_dead) {
        if (httpd->server_fd4 != -1) {
            shutdown(httpd->server_fd4, SHUT_RDWR);
            CLOSESOCKET(httpd->server_fd4);
            httpd->server_fd4 = -1;
        }
        if (httpd->server_fd6 != -1) {
            shutdown(httpd->server_fd6, SHUT_RDWR);
            CLOSESOCKET(httpd->server_fd6);
            httpd->server_fd6 = -1;
        }
    } else {
        httpd->server_fd4 = -1;
        httpd->server_fd6 = -1;
    }

    // Ensure running reflects the actual state
    MUTEX_LOCK(httpd->run_mutex);
    httpd->running = 0;
    MUTEX_UNLOCK(httpd->run_mutex);

    logger_log(httpd->logger, LOGGER_DEBUG, "Exiting httpd thread");

    /* Last, after every connection above went through conn_destroy: tell
     * the app layer the listener is gone so it can rebuild the server. */
    if (listener_dead && httpd->callbacks.listener_died) {
        httpd->callbacks.listener_died(httpd->callbacks.opaque);
    }

    return 0;
}

int
httpd_start(httpd_t *httpd, unsigned short *port)
{
    /* How many connection attempts are kept in queue */
    int backlog = 5;

    fprintf(stderr, "[httpd_start] called: httpd=%p port=%p\n", httpd, port);
    if (!httpd) {
        fprintf(stderr, "[httpd_start] httpd is NULL!\n");
        return -1;
    }
    if (!port) {
        fprintf(stderr, "[httpd_start] port is NULL!\n");
        return -1;
    }
    fprintf(stderr, "[httpd_start] httpd->logger=%p\n", httpd->logger);
    fprintf(stderr, "[httpd_start] httpd->running=%d joined=%d\n", httpd->running, httpd->joined);

    MUTEX_LOCK(httpd->run_mutex);
    fprintf(stderr, "[httpd_start] acquired mutex\n");
    if (httpd->running || !httpd->joined) {
        fprintf(stderr, "[httpd_start] already running, returning 0\n");
        MUTEX_UNLOCK(httpd->run_mutex);
        return 0;
    }
    
    // Reset socket fds if they were closed
    if (httpd->server_fd4 == -1) {
        fprintf(stderr, "[httpd_start] server_fd4 is -1, need to reinitialize\n");
    }
    if (httpd->server_fd6 == -1) {
        fprintf(stderr, "[httpd_start] server_fd6 is -1, need to reinitialize\n");
    }

    fprintf(stderr, "[httpd_start] calling netutils_init_socket for IPv4\n");
    httpd->server_fd4 = netutils_init_socket(port, 0, 0);
    fprintf(stderr, "[httpd_start] server_fd4=%d\n", httpd->server_fd4);
    if (httpd->server_fd4 == -1) {
        fprintf(stderr, "[httpd_start] Error initialising IPv4 socket %d\n", SOCKET_GET_ERROR());
        MUTEX_UNLOCK(httpd->run_mutex);
        return -1;
    }
    fprintf(stderr, "[httpd_start] calling netutils_init_socket for IPv6\n");
    httpd->server_fd6 = netutils_init_socket(port, 1, 0);
    fprintf(stderr, "[httpd_start] server_fd6=%d\n", httpd->server_fd6);
        if (httpd->server_fd6 == -1) {
            fprintf(stderr, "[httpd_start] Error initialising IPv6 socket %d\n", SOCKET_GET_ERROR());
            fprintf(stderr, "[httpd_start] Continuing without IPv6 support\n");
        }

    fprintf(stderr, "[httpd_start] calling listen on IPv4 socket\n");
    if (httpd->server_fd4 != -1 && listen(httpd->server_fd4, backlog) == -1) {
        fprintf(stderr, "[httpd_start] Error listening to IPv4 socket\n");
        CLOSESOCKET(httpd->server_fd4);
        CLOSESOCKET(httpd->server_fd6);
        MUTEX_UNLOCK(httpd->run_mutex);
        return -2;
    }
    fprintf(stderr, "[httpd_start] calling listen on IPv6 socket\n");
    if (httpd->server_fd6 != -1 && listen(httpd->server_fd6, backlog) == -1) {
        fprintf(stderr, "[httpd_start] Error listening to IPv6 socket\n");
        CLOSESOCKET(httpd->server_fd4);
        CLOSESOCKET(httpd->server_fd6);
        MUTEX_UNLOCK(httpd->run_mutex);
        return -2;
    }
    fprintf(stderr, "[httpd_start] Initialized server socket(s)\n");

    /* Set values correctly and create new thread */
    httpd->running = 1;
    httpd->joined = 0;
    fprintf(stderr, "[httpd_start] creating httpd_thread\n");
    THREAD_CREATE(httpd->thread, httpd_thread, httpd);
    fprintf(stderr, "[httpd_start] thread created\n");
    MUTEX_UNLOCK(httpd->run_mutex);

    return 1;
}

int
httpd_is_running(httpd_t *httpd)
{
    int running;

    assert(httpd);

    MUTEX_LOCK(httpd->run_mutex);
    running = httpd->running || !httpd->joined;
    MUTEX_UNLOCK(httpd->run_mutex);

    return running;
}

void
httpd_stop(httpd_t *httpd)
{
    assert(httpd);

    MUTEX_LOCK(httpd->run_mutex);
    if (!httpd->running || httpd->joined) {
        MUTEX_UNLOCK(httpd->run_mutex);
        return;
    }
    httpd->running = 0;
    MUTEX_UNLOCK(httpd->run_mutex);

    THREAD_JOIN(httpd->thread);

    MUTEX_LOCK(httpd->run_mutex);
    httpd->joined = 1;
    MUTEX_UNLOCK(httpd->run_mutex);
}

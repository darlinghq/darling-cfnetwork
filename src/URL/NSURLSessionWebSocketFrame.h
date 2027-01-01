//
//  NSURLSessionWebSocketFrame.h
//  CFNetwork
//
//  Copyright (C) 2027 Lubos Dolezel
//
//  Darling is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
#ifndef NSURLSESSIONWEBSOCKETFRAME_H
#define NSURLSESSIONWEBSOCKETFRAME_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
    kOpcodeContinuation = 0x0,
    kOpcodeText = 0x1,
    kOpcodeBinary = 0x2,
    kOpcodeClose = 0x8,
    kOpcodePing = 0x9,
    kOpcodePong = 0xa,
};

enum { WebSocketMaximumHeaderLength = 14 };

typedef enum {
    WebSocketFrameComplete,
    WebSocketFrameIncomplete,
    WebSocketFrameInvalid,
    WebSocketFrameTooLarge,
} WebSocketFrameResult;

typedef struct {
    size_t headerLength;
    size_t payloadLength;
    uint8_t opcode;
    bool final;
} WebSocketFrame;

__attribute__((visibility("hidden"))) size_t _WebSocketWriteClientHeader(uint8_t header[WebSocketMaximumHeaderLength],
    uint8_t opcode, size_t length, const uint8_t mask[4]);
__attribute__((visibility("hidden"))) void _WebSocketMaskPayload(uint8_t *payload, size_t length, const uint8_t mask[4]);
__attribute__((visibility("hidden"))) WebSocketFrameResult _WebSocketReadServerFrame(const uint8_t *bytes, size_t available,
    bool continuing, size_t fragmentLength, size_t messageLimit, WebSocketFrame *frame);

#endif

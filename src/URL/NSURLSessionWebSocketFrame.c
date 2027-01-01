//
//  NSURLSessionWebSocketFrame.c
//  CFNetwork
//
//  Copyright (C) 2027 Lubos Dolezel
//
//  Darling is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
#include "NSURLSessionWebSocketFrame.h"

#include <string.h>

// Client frames always carry a mask. The caller supplies four fresh random bytes.
size_t _WebSocketWriteClientHeader(uint8_t header[WebSocketMaximumHeaderLength],
    uint8_t opcode, size_t length, const uint8_t mask[4])
{
    size_t headerLength = 2;
    header[0] = 0x80 | opcode;
    if (length < 126)
    {
        header[1] = 0x80 | length;
    }
    else if (length <= UINT16_MAX)
    {
        header[1] = 0x80 | 126;
        header[2] = length >> 8;
        header[3] = length;
        headerLength = 4;
    }
    else
    {
        header[1] = 0x80 | 127;
        for (size_t i = 0; i < 8; i++)
            header[2 + i] = (uint64_t)length >> (56 - 8 * i);
        headerLength = 10;
    }
    memcpy(header + headerLength, mask, 4);
    return headerLength + 4;
}

void _WebSocketMaskPayload(uint8_t *payload, size_t length, const uint8_t mask[4])
{
    for (size_t i = 0; i < length; i++)
        payload[i] ^= mask[i % 4];
}

WebSocketFrameResult _WebSocketReadServerFrame(const uint8_t *bytes, size_t available,
    bool continuing, size_t fragmentLength, size_t messageLimit, WebSocketFrame *frame)
{
    if (available < 2)
        return WebSocketFrameIncomplete;

    const bool final = (bytes[0] & 0x80) != 0;
    const uint8_t opcode = bytes[0] & 0x0f;
    const bool control = (opcode & 0x08) != 0;
    const bool knownOpcode = opcode <= kOpcodeBinary || (opcode >= kOpcodeClose && opcode <= kOpcodePong);
    uint64_t length = bytes[1] & 0x7f;
    if ((bytes[0] & 0x70) || (bytes[1] & 0x80) || !knownOpcode ||
        (control && (!final || length > 125)) ||
        (!control && ((opcode == kOpcodeContinuation) != continuing)))
        return WebSocketFrameInvalid;

    // Extended lengths are big-endian and must use the shortest representation.
    size_t headerLength = 2;
    if (length == 126)
    {
        headerLength = 4;
        if (available < headerLength)
            return WebSocketFrameIncomplete;
        length = ((uint64_t)bytes[2] << 8) | bytes[3];
        if (length < 126)
            return WebSocketFrameInvalid;
    }
    else if (length == 127)
    {
        headerLength = 10;
        if (available < headerLength)
            return WebSocketFrameIncomplete;
        if (bytes[2] & 0x80)
            return WebSocketFrameInvalid;
        length = 0;
        for (size_t i = 2; i < headerLength; i++)
            length = (length << 8) | bytes[i];
        if (length <= UINT16_MAX)
            return WebSocketFrameInvalid;
    }

    // Subtract before comparing so a declared length cannot wrap the total.
    if (!control && (fragmentLength > messageLimit || length > messageLimit - fragmentLength))
        return WebSocketFrameTooLarge;
    if (length > available - headerLength)
        return WebSocketFrameIncomplete;

    frame->headerLength = headerLength;
    frame->payloadLength = (size_t)length;
    frame->opcode = opcode;
    frame->final = final;
    return WebSocketFrameComplete;
}

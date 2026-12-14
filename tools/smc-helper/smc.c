/*
 * Apple System Management Control (SMC) Tool
 * Copyright (C) 2006 devnull
 * Portions Copyright (C) 2013 Michael Wilber
 * Portions Copyright (C) 2026 Ardhitama
 *
 * Based on smc-command from smcFanControl by Hendrik Holtmann
 * (https://github.com/hholtmann/smcFanControl), changed into FanMac's
 * standalone fan speed control helper.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, see <https://www.gnu.org/licenses/>.
 */

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <IOKit/IOKitLib.h>
#include "smc.h"

static io_connect_t g_conn = 0;

#pragma mark - Helper Functions

UInt32 _strtoul(char *str, int size, int base)
{
    UInt32 total = 0;
    (void)base;

    for (int i = 0; i < size; i++)
    {
        total |= ((UInt32)(unsigned char)str[i]) << ((size - 1 - i) * 8);
    }
    return total;
}

void _ultostr(char *str, UInt32 val)
{
    str[0] = '\0';
    sprintf(str, "%c%c%c%c",
            (unsigned int) val >> 24,
            (unsigned int) val >> 16,
            (unsigned int) val >> 8,
            (unsigned int) val);
}

float _strtof(unsigned char *str, int size, int e)
{
    if (size <= 0)
        return 0.0f;
    float total = 0;
    
    for (int i = 0; i < size; i++)
    {
        if (i == (size - 1))
            total += (str[i] & 0xff) >> e;
        else
            total += str[i] << (size - 1 - i) * (8 - e);
    }
    
    total += (str[size - 1] & 0x03) * 0.25f;
    return total;
}

float getFloatFromVal(SMCVal_t val)
{
    float fval = -1.0f;

    if (val.dataSize > 0)
    {
        if (strcmp(val.dataType, DATATYPE_FLT) == 0 && val.dataSize == 4) {
             memcpy(&fval, val.bytes, sizeof(float));
        }
        else if (strcmp(val.dataType, DATATYPE_FPE2) == 0 && val.dataSize == 2) {
             fval = _strtof(val.bytes, val.dataSize, 2);
        }
        else if (strcmp(val.dataType, DATATYPE_UINT16) == 0 && val.dataSize == 2) {
             fval = (float)_strtoul((char *)val.bytes, val.dataSize, 10);
        }
        else if (strcmp(val.dataType, DATATYPE_UINT8) == 0 && val.dataSize == 1) {
             fval = (float)_strtoul((char *)val.bytes, val.dataSize, 10);
        }
    }
    return fval;
}

#pragma mark - SMC Functions

kern_return_t SMCCall(int index, SMCKeyData_t *inputStructure, SMCKeyData_t *outputStructure, io_connect_t conn)
{
    size_t structureInputSize = sizeof(SMCKeyData_t);
    size_t structureOutputSize = sizeof(SMCKeyData_t);
    
    return IOConnectCallStructMethod(conn, index, inputStructure, structureInputSize, outputStructure, &structureOutputSize);
}

kern_return_t SMCOpen(io_connect_t *conn)
{
    kern_return_t result;
    mach_port_t   masterPort;
    io_iterator_t iterator;
    io_object_t   device;
    
    IOMainPort(MACH_PORT_NULL, &masterPort);
    
    CFMutableDictionaryRef matchingDictionary = IOServiceMatching("AppleSMC");
    result = IOServiceGetMatchingServices(masterPort, matchingDictionary, &iterator);
    if (result != kIOReturnSuccess)
    {
        fprintf(stderr, "Error: IOServiceGetMatchingServices() = %08x\n", result);
        return result;
    }
    
    device = IOIteratorNext(iterator);
    IOObjectRelease(iterator);
    if (device == 0)
    {
        fprintf(stderr, "Error: no SMC found\n");
        return kIOReturnNotFound;
    }
    
    result = IOServiceOpen(device, mach_task_self(), 0, conn);
    IOObjectRelease(device);
    if (result != kIOReturnSuccess)
    {
        fprintf(stderr, "Error: IOServiceOpen() = %08x\n", result);
        return result;
    }
    
    return kIOReturnSuccess;
}

kern_return_t SMCClose(io_connect_t conn)
{
    return IOServiceClose(conn);
}

kern_return_t SMCGetKeyInfo(UInt32 key, SMCKeyData_keyInfo_t *keyInfo, io_connect_t conn)
{
    SMCKeyData_t inputStructure;
    SMCKeyData_t outputStructure;
    kern_return_t result;
    
    memset(&inputStructure, 0, sizeof(SMCKeyData_t));
    memset(&outputStructure, 0, sizeof(SMCKeyData_t));
    
    inputStructure.key = key;
    inputStructure.data8 = SMC_CMD_READ_KEYINFO;
    
    result = SMCCall(KERNEL_INDEX_SMC, &inputStructure, &outputStructure, conn);
    if (result == kIOReturnSuccess)
    {
        if (outputStructure.result != 0)
            return kIOReturnError;
        *keyInfo = outputStructure.keyInfo;
    }
    
    return result;
}

kern_return_t SMCReadKey(UInt32Char_t key, SMCVal_t *val, io_connect_t conn)
{
    kern_return_t result;
    SMCKeyData_t  inputStructure;
    SMCKeyData_t  outputStructure;
    
    memset(&inputStructure, 0, sizeof(SMCKeyData_t));
    memset(&outputStructure, 0, sizeof(SMCKeyData_t));
    memset(val, 0, sizeof(SMCVal_t));
    
    inputStructure.key = _strtoul(key, 4, 16);
    snprintf(val->key, sizeof val->key, "%s", key);
    
    result = SMCGetKeyInfo(inputStructure.key, &outputStructure.keyInfo, conn);
    if (result != kIOReturnSuccess)
    {
        return result;
    }
    
    val->dataSize = outputStructure.keyInfo.dataSize;
    _ultostr(val->dataType, outputStructure.keyInfo.dataType);
    inputStructure.keyInfo.dataSize = val->dataSize;
    inputStructure.data8 = SMC_CMD_READ_BYTES;
    
    result = SMCCall(KERNEL_INDEX_SMC, &inputStructure, &outputStructure, conn);
    if (result != kIOReturnSuccess || outputStructure.result != 0)
    {
        return result != kIOReturnSuccess ? result : kIOReturnError;
    }
    
    memcpy(val->bytes, outputStructure.bytes, sizeof(outputStructure.bytes));
    
    return kIOReturnSuccess;
}

kern_return_t SMCWriteKey(SMCVal_t writeVal, io_connect_t conn)
{
    kern_return_t result;
    SMCKeyData_t  inputStructure;
    SMCKeyData_t  outputStructure;
    SMCVal_t      readVal;
    
    // First read to get dataSize
    result = SMCReadKey(writeVal.key, &readVal, conn);
    if (result != kIOReturnSuccess)
    {
        fprintf(stderr, "Error: SMCReadKey failed for %s: %08x\n", writeVal.key, result);
        return result;
    }
    
    if (readVal.dataSize != writeVal.dataSize)
    {
        fprintf(stderr, "Error: dataSize mismatch (read=%u, write=%u)\n", readVal.dataSize, writeVal.dataSize);
        return kIOReturnError;
    }
    
    memset(&inputStructure, 0, sizeof(SMCKeyData_t));
    memset(&outputStructure, 0, sizeof(SMCKeyData_t));
    
    inputStructure.key = _strtoul(writeVal.key, 4, 16);
    inputStructure.data8 = SMC_CMD_WRITE_BYTES;
    inputStructure.keyInfo.dataSize = writeVal.dataSize;
    memcpy(inputStructure.bytes, writeVal.bytes, sizeof(writeVal.bytes));
    
    result = SMCCall(KERNEL_INDEX_SMC, &inputStructure, &outputStructure, conn);
    if (result != kIOReturnSuccess || outputStructure.result != 0)
    {
        fprintf(stderr, "Error: SMCCall write failed: kr=%08x smc=0x%02x\n",
                result, (unsigned char)outputStructure.result);
        return result != kIOReturnSuccess ? result : kIOReturnError;
    }
    
    return kIOReturnSuccess;
}

#pragma mark - Fan Control Functions

// The number of fans, or -1 if FNum can't be read. A Mac without fans
// reports 0, which must not pass for an unreadable count.
int getFanCount(io_connect_t conn)
{
    SMCVal_t val;
    kern_return_t result = SMCReadKey("FNum", &val, conn);
    if (result != kIOReturnSuccess || val.dataSize == 0 || val.dataSize > 4)
        return -1;
    return (int)_strtoul((char *)val.bytes, val.dataSize, 10);
}

// Reject out-of-range fan indices before any "F%d..." key is formatted. This
// runs as root via a NOPASSWD sudoers rule, so an unbounded fanNum would let a
// caller overflow the small key buffers below; bound it to the real fan count.
// Taking a fan off macOS's control needs a fan the SMC counts. Handing one
// back stays possible when the count can't be read, so a failed read never
// keeps a fan out of macOS's hands.
static int validFan(int fanNum, int handingBack, io_connect_t conn)
{
    if (fanNum < 0)
        return 0;
    int n = getFanCount(conn);
    if (n < 0)
        return handingBack && fanNum < 8;
    return fanNum < n && fanNum < 10;
}

static float readFanFloatKey(const char *fmt, int fanNum, io_connect_t conn)
{
    SMCVal_t val;
    char key[8];
    snprintf(key, sizeof key, fmt, fanNum);
    return SMCReadKey(key, &val, conn) == kIOReturnSuccess ? getFloatFromVal(val) : -1;
}

float getFanSpeed(int fanNum, io_connect_t conn)    { return readFanFloatKey("F%dAc", fanNum, conn); }
float getFanMinSpeed(int fanNum, io_connect_t conn) { return readFanFloatKey("F%dMn", fanNum, conn); }
float getFanMaxSpeed(int fanNum, io_connect_t conn) { return readFanFloatKey("F%dMx", fanNum, conn); }

// Mode-key casing varies by silicon: F%dMd (Intel/M1-M4), F%dmd (M5).
// Probe once, cache the template.
static const char *fanModeTemplate(io_connect_t conn)
{
    static char tmpl[8] = "";
    if (tmpl[0] == '\0')
    {
        SMCKeyData_keyInfo_t ki;
        if (SMCGetKeyInfo(_strtoul("F0Md", 4, 16), &ki, conn) == kIOReturnSuccess && ki.dataSize > 0)
            strcpy(tmpl, "F%dMd");
        else
            strcpy(tmpl, "F%dmd");
    }
    return tmpl;
}

static void fanModeKey(char *buf, int fanNum, io_connect_t conn)
{
    sprintf(buf, fanModeTemplate(conn), fanNum);
}

// Whether this machine exposes the Ftst force-test key (absent on M5).
static int ftstAvailable(io_connect_t conn)
{
    static int checked = 0, avail = 0;
    if (!checked)
    {
        SMCKeyData_keyInfo_t ki;
        avail = (SMCGetKeyInfo(_strtoul("Ftst", 4, 16), &ki, conn) == kIOReturnSuccess && ki.dataSize > 0);
        checked = 1;
    }
    return avail;
}

static void writeFtst(int value, io_connect_t conn)
{
    SMCKeyData_keyInfo_t ki;
    UInt32 key = _strtoul("Ftst", 4, 16);
    if (SMCGetKeyInfo(key, &ki, conn) != kIOReturnSuccess || ki.dataSize < 1)
        return;

    SMCKeyData_t in, out;
    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    in.key = key;
    in.data8 = SMC_CMD_WRITE_BYTES;
    in.keyInfo.dataSize = ki.dataSize;
    in.bytes[0] = (UInt8)value;
    SMCCall(KERNEL_INDEX_SMC, &in, &out, conn);
}

// Write the fan mode key and return the SMC firmware result byte:
//   0    success
//   0x82 firmware rejected (thermalmonitord holding SYSTEM mode)
//   -1   IOKit call failed or key absent
// NOTE: the generic SMCWriteKey ignores this byte, which is exactly why a
// direct mode write "succeeds" yet doesn't stick in SYSTEM mode.
static int writeFanModeRaw(int fanNum, int mode, io_connect_t conn)
{
    char keyStr[8];
    fanModeKey(keyStr, fanNum, conn);
    UInt32 key = _strtoul(keyStr, 4, 16);

    SMCKeyData_keyInfo_t ki;
    if (SMCGetKeyInfo(key, &ki, conn) != kIOReturnSuccess || ki.dataSize != 1)
        return -1;

    SMCKeyData_t in, out;
    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    in.key = key;
    in.data8 = SMC_CMD_WRITE_BYTES;
    in.keyInfo.dataSize = 1;
    in.bytes[0] = (UInt8)mode;
    if (SMCCall(KERNEL_INDEX_SMC, &in, &out, conn) != kIOReturnSuccess)
        return -1;
    return out.result;
}

// Read the fan mode key, returning the raw byte (0/1/3) or -1 on failure.
static int readFanModeRaw(int fanNum, io_connect_t conn)
{
    char key[8];
    fanModeKey(key, fanNum, conn);

    SMCVal_t val;
    if (SMCReadKey(key, &val, conn) != kIOReturnSuccess || val.dataSize != 1)
        return -1;
    return val.bytes[0];
}

static int otherManualFanExists(int excludingFan, io_connect_t conn)
{
    int fans = getFanCount(conn);
    for (int i = 0; i < fans && i < 10; i++)
        if (i != excludingFan && readFanModeRaw(i, conn) == 1)
            return 1;
    return 0;
}

// Take manual control of a fan so F%dTg writes stick, at any temperature.
//
// A direct mode=1 write is enough from AUTO. From SYSTEM (mode 3) the firmware
// either rejects the write (0x82) or accepts it but thermalmonitord reclaims it
// within a polling cycle, so the fan never actually leaves system control. We
// therefore VERIFY the mode actually stuck rather than trusting the write
// result; if it did not, we set Ftst=1 to suppress thermalmonitord and retry
// mode=1 until it holds (the daemon yields a few seconds after Ftst=1).
//
// Mechanism from agoodkind/macos-smc-fan (MIT).
kern_return_t unlockFanManual(int fanNum, io_connect_t conn)
{
    // Phase 1: direct write, then confirm it took.
    writeFanModeRaw(fanNum, 1, conn);
    usleep(200000); // 0.2s: long enough for a reclaim to show up
    if (readFanModeRaw(fanNum, conn) == 1)
        return kIOReturnSuccess;

    // Phase 2: thermalmonitord is holding system mode. Suppress it via Ftst,
    // then retry mode=1 until it sticks.
    if (ftstAvailable(conn))
    {
        writeFtst(1, conn);
        usleep(500000); // 0.5s
        for (int i = 0; i < 100; i++) // up to ~10s
        {
            writeFanModeRaw(fanNum, 1, conn);
            usleep(100000); // 0.1s
            if (readFanModeRaw(fanNum, conn) == 1)
                return kIOReturnSuccess;
        }

        // The unlock failed. Drop the Ftst we raised so thermalmonitord keeps
        // full control, unless another fan is manual and still relies on it.
        if (!otherManualFanExists(fanNum, conn))
            writeFtst(0, conn);
    }

    return kIOReturnError;
}

kern_return_t setFanMode(int fanNum, int mode, io_connect_t conn)
{
    SMCVal_t val;
    char key[8];
    fanModeKey(key, fanNum, conn);

    kern_return_t result = SMCReadKey(key, &val, conn);
    if (result != kIOReturnSuccess)
    {
        // mode key might not exist on some systems
        return kIOReturnSuccess; // Not an error, just skip
    }

    if (val.dataSize == 1)
    {
        val.bytes[0] = (UInt8)mode;
        sprintf(val.key, "%s", key);
        result = SMCWriteKey(val, conn);
    }

    return result;
}

kern_return_t setFanSpeed(int fanNum, int speed, io_connect_t conn)
{
    SMCVal_t val;
    char key[8];

    // Clamp to the fan's own reported envelope so a bad caller can't push a
    // nonsense target through the root helper. F{n}Mn/F{n}Mx are the hardware
    // floor and ceiling. The floor matters most: manual mode may also suppress
    // thermalmonitord (Ftst), so a 0 RPM target would leave the fan stopped.
    // Fallbacks match the app's FanRPMBounds when a key is unreadable.
    float fmin = getFanMinSpeed(fanNum, conn);
    float fmax = getFanMaxSpeed(fanNum, conn);
    int floorRPM = fmin > 0 ? (int)fmin : 1000;
    int ceilingRPM = fmax > 0 ? (int)fmax : 8000;
    if (speed < floorRPM)
        speed = floorRPM;
    if (speed > ceilingRPM)
        speed = ceilingRPM;

    // Fast path: if the fan is already in manual mode, skip the 200 ms unlock
    // verification sleep and write F%dTg directly; fall back to unlockFanManual
    // if the fan is not manual or if the firmware rejects the write.
    int alreadyManual = (readFanModeRaw(fanNum, conn) == 1);
    if (!alreadyManual && unlockFanManual(fanNum, conn) != kIOReturnSuccess)
    {
        fprintf(stderr, "Error: could not take manual control of fan %d\n", fanNum);
        return kIOReturnError;
    }

    // Then set target speed using F{n}Tg
    snprintf(key, sizeof key, "F%dTg", fanNum);
    
    kern_return_t result = SMCReadKey(key, &val, conn);
    if (result != kIOReturnSuccess)
    {
        fprintf(stderr, "Error: Cannot read %s\n", key);
        return result;
    }
    
    // Encode based on data type
    if (strcmp(val.dataType, DATATYPE_FLT) == 0 && val.dataSize == 4)
    {
        // float type (Apple Silicon)
        float fspeed = (float)speed;
        memcpy(val.bytes, &fspeed, sizeof(float));
    }
    else if (strcmp(val.dataType, DATATYPE_FPE2) == 0 && val.dataSize == 2)
    {
        // fpe2 encoding (Intel): value << 2, big endian
        UInt16 encoded = (UInt16)(speed << 2);
        val.bytes[0] = (encoded >> 8) & 0xFF;
        val.bytes[1] = encoded & 0xFF;
    }
    else
    {
        fprintf(stderr, "Error: Unknown type %s for %s\n", val.dataType, key);
        return kIOReturnError;
    }
    
    sprintf(val.key, "%s", key);
    
    result = SMCWriteKey(val, conn);
    if (result != kIOReturnSuccess && alreadyManual)
    {
        if (unlockFanManual(fanNum, conn) == kIOReturnSuccess)
            result = SMCWriteKey(val, conn);
    }
    return result;
}

kern_return_t setFanAuto(int fanNum, io_connect_t conn)
{
    // Hand control back to thermalmonitord, then clear Ftst once no other fan remains manual.
    kern_return_t result = setFanMode(fanNum, 0, conn);
    if (ftstAvailable(conn) && !otherManualFanExists(fanNum, conn))
        writeFtst(0, conn);
    return result;
}

void printFanInfo(io_connect_t conn)
{
    int numFans = getFanCount(conn);
    if (numFans < 0)
    {
        printf("Total fans: unknown (FNum unreadable)\n");
        return;
    }
    printf("Total fans: %d\n", numFans);
    
    // Keys are four characters, so "F%d.." holds fan numbers 0 to 9.
    for (int i = 0; i < numFans && i < 10; i++)
    {
        SMCVal_t val;
        char key[8];

        printf("\nFan #%d:\n", i);

        // Current speed
        printf("  Current speed: %.0f RPM\n", getFanSpeed(i, conn));

        // Min speed
        snprintf(key, sizeof key, "F%dMn", i);
        if (SMCReadKey(key, &val, conn) == kIOReturnSuccess)
        {
            printf("  Min speed: %.0f RPM (type: %s)\n", getFloatFromVal(val), val.dataType);
        }

        // Max speed
        snprintf(key, sizeof key, "F%dMx", i);
        if (SMCReadKey(key, &val, conn) == kIOReturnSuccess)
        {
            printf("  Max speed: %.0f RPM\n", getFloatFromVal(val));
        }

        // Target speed
        snprintf(key, sizeof key, "F%dTg", i);
        if (SMCReadKey(key, &val, conn) == kIOReturnSuccess)
        {
            printf("  Target speed: %.0f RPM\n", getFloatFromVal(val));
        }
    }
}

void usage(const char *prog)
{
    printf("SMC Fan Control Helper\n");
    printf("Usage:\n");
    printf("  %s info                     - Show fan information\n", prog);
    printf("  %s set <FAN#> <RPM>         - Set fan target speed (forced mode)\n", prog);
    printf("  %s auto <FAN#>              - Set fan back to automatic mode\n", prog);
    printf("\n");
    printf("Examples:\n");
    printf("  %s set 0 3500               - Set fan 0 to 3500 RPM\n", prog);
    printf("  %s auto 0                   - Set fan 0 back to automatic\n", prog);
}

static int parseIntArg(const char *arg, int *out)
{
    if (!arg || arg[0] == '\0')
        return 0;
    char *end = NULL;
    errno = 0;
    long value = strtol(arg, &end, 10);
    if (errno != 0 || end == arg || *end != '\0' || value < INT_MIN || value > INT_MAX)
        return 0;
    *out = (int)value;
    return 1;
}

int main(int argc, char *argv[])
{
    kern_return_t result;
    
    if (argc < 2)
    {
        usage(argv[0]);
        return 1;
    }
    
    result = SMCOpen(&g_conn);
    if (result != kIOReturnSuccess)
    {
        fprintf(stderr, "Error: Cannot open SMC connection\n");
        return 1;
    }
    
    const char *cmd = argv[1];
    
    if (strcmp(cmd, "info") == 0)
    {
        printFanInfo(g_conn);
    }
    else if (strcmp(cmd, "set") == 0)
    {
        if (argc < 4)
        {
            fprintf(stderr, "Error: specify fan number and speed\n");
            fprintf(stderr, "Usage: %s set <FAN#> <RPM>\n", argv[0]);
            SMCClose(g_conn);
            return 1;
        }
        int fanNum = 0, speed = 0;
        if (!parseIntArg(argv[2], &fanNum) || !parseIntArg(argv[3], &speed))
        {
            fprintf(stderr, "Error: fan number and speed must be integers\n");
            SMCClose(g_conn);
            return 1;
        }

        if (!validFan(fanNum, 0, g_conn))
        {
            fprintf(stderr, "Error: fan %d out of range (have %d fans)\n", fanNum, getFanCount(g_conn));
            SMCClose(g_conn);
            return 1;
        }

        printf("Setting fan %d to %d RPM (forced mode)...\n", fanNum, speed);
        result = setFanSpeed(fanNum, speed, g_conn);
        if (result == kIOReturnSuccess)
        {
            printf("Success!\n");
            // Verify
            float current = getFanSpeed(fanNum, g_conn);
            SMCVal_t val;
            char key[8];
            snprintf(key, sizeof key, "F%dTg", fanNum);
            SMCReadKey(key, &val, g_conn);
            printf("Target speed: %.0f RPM\n", getFloatFromVal(val));
            printf("Current speed: %.0f RPM\n", current);
        }
        else
        {
            fprintf(stderr, "Error: Failed to set fan speed: %08x\n", result);
            if (result == kIOReturnNotPrivileged)
            {
                fprintf(stderr, "Hint: Run with sudo for privileged operations\n");
            }
            SMCClose(g_conn);
            return 1;
        }
    }
    else if (strcmp(cmd, "auto") == 0)
    {
        if (argc < 3)
        {
            fprintf(stderr, "Error: specify fan number\n");
            fprintf(stderr, "Usage: %s auto <FAN#>\n", argv[0]);
            SMCClose(g_conn);
            return 1;
        }
        int fanNum = 0;
        if (!parseIntArg(argv[2], &fanNum))
        {
            fprintf(stderr, "Error: fan number must be an integer\n");
            SMCClose(g_conn);
            return 1;
        }

        if (!validFan(fanNum, 1, g_conn))
        {
            fprintf(stderr, "Error: fan %d out of range (have %d fans)\n", fanNum, getFanCount(g_conn));
            SMCClose(g_conn);
            return 1;
        }

        printf("Setting fan %d to automatic mode...\n", fanNum);
        result = setFanAuto(fanNum, g_conn);
        if (result == kIOReturnSuccess)
        {
            printf("Success! Fan %d is now in automatic mode.\n", fanNum);
        }
        else
        {
            fprintf(stderr, "Error: Failed to set fan mode: %08x\n", result);
            SMCClose(g_conn);
            return 1;
        }
    }
    else
    {
        fprintf(stderr, "Unknown command: %s\n", cmd);
        usage(argv[0]);
        SMCClose(g_conn);
        return 1;
    }
    
    SMCClose(g_conn);
    return 0;
}

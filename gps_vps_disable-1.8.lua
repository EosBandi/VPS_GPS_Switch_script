-- version: 1.8

local SCRIPT_VERSION = 1.8
local GPS1_IDENTIFIER = 0
local GPS2_IDENTIFIER = 1
local GPS_ON = true
local DISABLE_GPS_RC_OPTION = 65

local DISABLE_GPS1_RC_OPTION = 300 -- dedicated switch for GPS-1
local DISABLE_GPS2_RC_OPTION = 301 -- dedicated switch for GPS-2

local GPS1_FORCED_OFF = false      -- latched states
local GPS2_FORCED_OFF = false

-- Cutoff parameters for GPS health metrics
local MIN_NUM_SATS_GPS1 = 8
local MAX_HDOP_GPS1 = 160
local MAX_HORIZONTAL_ACCURACY_GPS1 = 5
local MAX_VERTICAL_ACCURACY_GPS1 = 8
local MAX_SPEED_ACCURACY_GPS1 = 1.8

-- GPS 2 is VPS, Micro VPS sends 7 satellites in normal operation
local MIN_NUM_SATS_GPS2 = 6

-- How often we run the script in milliseconds
local TIME_BETWEEN_CHECKS = 250

-- GPS metrics must be healthy for at least this many milliseconds before we allow turning GPS back on
local TIME_REQUIRED_TO_PASS_HIGH = 15000
local TIME_REQUIRED_TO_PASS_LOW = 5000
local LOW_ALTITUDE_CUTOFF = 200

local LAST_GPS_FAIL_TIME_GPS1 = 0.0
local LAST_GPS_FAIL_TIME_GPS2 = 0.0
local START_TIME = 0.0
local SCRIPT_STARTED = false
local LAST_PRINT_TIME = 0.0

local LEAVE_OFF = false

-- If the user has turned GPS on manually on the controller, then we should leave it on for at least USER_TURNON_LAG
-- milliseconds
local USER_TURNON_TIME = 0.0
local USER_TURNON_LAG = 2000

local GPS_PRIMARY = Parameter()
GPS_PRIMARY:init('GPS_PRIMARY')

-- SCR_USER1 parameter is used to enable/disable this script. Set SCR_USER1 to 1 to enable script and to 0 to disable
-- script
local AUTO_GPS_DISABLING = Parameter()
AUTO_GPS_DISABLING:init('SCR_USER1')

-- gcs failsafe time 
local FS_GCS_TIMEOUT = Parameter()
FS_GCS_TIMEOUT:init('FS_GCS_TIMEOUT')

-- local DISABLE_GPS_CHANNEL = rc:find_channel_for_option(DISABLE_GPS_RC_OPTION)

local PRE_PRINT = "GPS_SCR_" .. SCRIPT_VERSION .. ": "

-- guard against uninitialized GPS
local function safe_num_sats(gps_idx)
    local ok, val = pcall(function() return gps:num_sats(gps_idx) end)
    if ok then return val end
    return nil
end

function get_gps_2_healthy(current_time)
    --[[
    Returns true if the gps is considered healthy by the script
    --]]

    local num_sats = safe_num_sats(GPS2_IDENTIFIER)

    if not num_sats then
        gcs:send_text(0, "Waiting for VPS initialization")
        return false
    end

    if num_sats < MIN_NUM_SATS_GPS2 then
        LAST_GPS_FAIL_TIME_GPS2 = current_time
    end

    local gps_ok = (current_time - LAST_GPS_FAIL_TIME_GPS2) > TIME_REQUIRED_TO_PASS_HIGH

    return gps_ok
end

function get_gps_1_healthy(current_time)
    --[[
    Returns true if the gps is considered healthy by the script
    --]]

    -- Sometimes GPS does not give accuracy measurements and returns nil
    local vertical_accuracy = gps:vertical_accuracy(GPS1_IDENTIFIER)
    local horizontal_accuracy = gps:horizontal_accuracy(GPS1_IDENTIFIER)
    local speed_accuracy = gps:speed_accuracy(GPS1_IDENTIFIER)

    if gps:num_sats(GPS1_IDENTIFIER) < MIN_NUM_SATS_GPS1 then
        LAST_GPS_FAIL_TIME_GPS1 = current_time
    elseif gps:get_hdop(GPS1_IDENTIFIER) > MAX_HDOP_GPS1 then
        LAST_GPS_FAIL_TIME_GPS1 = current_time
    elseif horizontal_accuracy and horizontal_accuracy > MAX_HORIZONTAL_ACCURACY_GPS1 then
        LAST_GPS_FAIL_TIME_GPS1 = current_time
    elseif vertical_accuracy and vertical_accuracy > MAX_VERTICAL_ACCURACY_GPS1 then
        LAST_GPS_FAIL_TIME_GPS1 = current_time
    elseif speed_accuracy and speed_accuracy > MAX_SPEED_ACCURACY_GPS1 then
        LAST_GPS_FAIL_TIME_GPS1 = current_time
    end

    -- If altitude is < 200m then turn gps again after 2 seconds of healthy signal, otherwise turnon again after 15
    -- seconds of healthy signal
    local time_required_to_pass = TIME_REQUIRED_TO_PASS_HIGH
    if ahrs:healthy() then
        local dist = ahrs:get_relative_position_NED_home()
        if dist then
            local relative_to_home_altitude = -1 * dist:z()

            if relative_to_home_altitude < LOW_ALTITUDE_CUTOFF then
                time_required_to_pass = TIME_REQUIRED_TO_PASS_LOW
            end
        end
    end

    local gps_ok = (current_time - LAST_GPS_FAIL_TIME_GPS1) > time_required_to_pass

    return gps_ok
end

function disable_gps_if_jammed()
    local current_time = millis()
    local gcs_fs_timeout = FS_GCS_TIMEOUT:get() * 1000 -- convert to milliseconds

    -- The position of the gps disabling switch - this could have been set by the user using the RC switch or by
    -- this script
    local gps_switch_position = rc:get_aux_cached(DISABLE_GPS_RC_OPTION)
        -- Read the two “LuaScript-x” knobs each cycle
    local gps1_sw = rc:get_aux_cached(DISABLE_GPS1_RC_OPTION) --  0 / 1 / 2   or  -1 if not configured
    local gps2_sw = rc:get_aux_cached(DISABLE_GPS2_RC_OPTION)

    -- if we are in gcs failsafe mode, always set the gps_switch_position to 0 (gps enabled)
    if ( (current_time  - gcs:last_seen()) > (gcs_fs_timeout + 1500) ) then
        gps_switch_position = 0
        gps1_sw = 0
        gps2_sw = 2
    end

    -- Case where user has turned GPS off manually using the RC switch
    if gps_switch_position == 2 and GPS_ON then
        gcs:send_text(6, PRE_PRINT .. "User disabled GPS")
        USER_TURNON_TIME = 0.0
        LEAVE_OFF = true
        GPS_ON = false
    end

    -- Case where user has turned GPS on manually using the RC switch
    if gps_switch_position == 0 and not GPS_ON then
        gcs:send_text(6, PRE_PRINT .. "User re-enabled GPS")
        USER_TURNON_TIME = current_time
        GPS_ON = true
        LEAVE_OFF = false
    end




    GPS1_FORCED_OFF = (gps1_sw == 2) -- HIGH  → OFF
    GPS2_FORCED_OFF = (gps2_sw == 2) -- HIGH  → OFF


    if START_TIME == 0.0 and current_time > 0.0 then
        START_TIME = current_time
    end

    -- Boolean which checks if script is enabled by the user with the SCR_USER1 parameter (set to 1)
    local allow_gps_disabling = AUTO_GPS_DISABLING:get() == 1

    -- Print message at boot to show user this script is active
    if not SCRIPT_STARTED and (current_time - START_TIME) > 5000 and allow_gps_disabling then
        gcs:send_text(6, PRE_PRINT .. "Auto disabling GPS script active...")
        SCRIPT_STARTED = true
    end

    -- Only disable gps if the script is enabled by the user
    if allow_gps_disabling then
        -- health tests (return-value suppressed when user forces off)
        local gps_ok_gps1 = get_gps_1_healthy(current_time)
        local gps_ok_gps2 = get_gps_2_healthy(current_time)

        -- If the user has turned GPS on manually on the controller, then we should leave it on for at least USER_TURNON_LAG
        local leave_on_for_now = (current_time - USER_TURNON_TIME) < USER_TURNON_LAG

        --------------------------------------------------------------------
        --  PRIMARY-SELECTION  (runs only when the backend is ON)
        --------------------------------------------------------------------
        if GPS_ON and not leave_on_for_now then
            if (not GPS1_FORCED_OFF) and gps_ok_gps1 then
                -- GPS-1 is the preferred sensor
                --gcs:send_text(0, PRE_PRINT .. "Setting primary to GPS 1")
                GPS_PRIMARY:set(GPS1_IDENTIFIER)
            elseif (not GPS2_FORCED_OFF) and gps_ok_gps2 then
                -- fall back to GPS-2 (VPS)
                --gcs:send_text(0, PRE_PRINT .. "Setting primary to GPS 2")
                GPS_PRIMARY:set(GPS2_IDENTIFIER)
            else
                -- neither sensor usable → shut the backend down
                rc:run_aux_function(DISABLE_GPS_RC_OPTION, 2)
                GPS_ON = false
                gcs:send_text(0, PRE_PRINT .. "All GPS disabled")
            end
            --------------------------------------------------------------------
        elseif not GPS_ON and not LEAVE_OFF then
            -- backend is OFF – bring it back whenever one unit becomes usable
            if (not GPS1_FORCED_OFF) and gps_ok_gps1 then
                GPS_PRIMARY:set(GPS1_IDENTIFIER)
                rc:run_aux_function(DISABLE_GPS_RC_OPTION, 0)
                GPS_ON = true
                gcs:send_text(0, PRE_PRINT .. "Re-enabled GPS-1")
            elseif (not GPS2_FORCED_OFF) and gps_ok_gps2 then
                GPS_PRIMARY:set(GPS2_IDENTIFIER)
                rc:run_aux_function(DISABLE_GPS_RC_OPTION, 0)
                GPS_ON = true
                gcs:send_text(0, PRE_PRINT .. "Re-enabled GPS-2 (VPS)")
            end
        end


        if (current_time - LAST_PRINT_TIME) > 5000 then
            if not GPS_ON then
                if gps_ok_gps1 then
                    gcs:send_text(0,
                        string.format(PRE_PRINT ..
                            "user disabled GPS but GPS 1 healthy, leaving off until manually re-enabled"))
                elseif gps_ok_gps2 then
                    gcs:send_text(0,
                        string.format(PRE_PRINT ..
                            "user disabled GPS but GPS 2 healthy, leaving off until manually re-enabled"))
                else
                    gcs:send_text(0, PRE_PRINT .. "All GPS disabled")
                end
            elseif SCRIPT_STARTED then
                local gps_primary_idx = GPS_PRIMARY:get()
                if gps_primary_idx  == GPS1_IDENTIFIER and gps_ok_gps1 then
                    gcs:send_text(0, PRE_PRINT .. "GPS (GPS 1) is enabled")
                elseif gps_primary_idx == GPS2_IDENTIFIER and gps_ok_gps2 then
                    gcs:send_text(0, PRE_PRINT .. "Visual Positioning (GPS 2) is enabled")
                end
            end
            LAST_PRINT_TIME = current_time
        end
    end
    return disable_gps_if_jammed, TIME_BETWEEN_CHECKS
end

return disable_gps_if_jammed()

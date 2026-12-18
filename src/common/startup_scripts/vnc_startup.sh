#!/bin/bash
### every exit != 0 fails the script
set -e

APP_NAME=$(basename "$0")

# Keep this path in sync with /etc/profile.d/kasm_ssh_agent.sh, written by
# install_ssh_agent.sh.
KASM_SSH_AGENT_DIR=/tmp/.kasm-ssh-agent
KASM_SSH_AGENT_SOCK="$KASM_SSH_AGENT_DIR/ssh-agent.sock"

log () {
    if [ ! -z "${1}" ]; then
        LOG_LEVEL="${2:-DEBUG}"
        INGEST_DATE=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
        echo "${INGEST_DATE} ${LOG_LEVEL} (${APP_NAME}): $1"
        if [ ! -z "${KASM_API_JWT}" ]  && [ ! -z "${KASM_API_HOST}" ]  && [ ! -z "${KASM_API_PORT}" ]; then
            set +e
            http_proxy="" https_proxy="" curl https://${KASM_API_HOST}:${KASM_API_PORT}/api/kasm_session_log?token=${KASM_API_JWT} --max-time 1 -X POST -H 'Content-Type: application/json' -d '[{ "host": "'"${KASM_ID}"'", "application": "Session", "ingest_date": "'"${INGEST_DATE}"'", "message": "'"$1"'", "levelname": "'"${LOG_LEVEL}"'", "process": "'"${APP_NAME}"'", "kasm_user_name": "'"${KASM_USER_NAME}"'", "kasm_id": "'"${KASM_ID}"'" }]' -k -s
            set -e
        fi
    fi
}

no_proxy="localhost,127.0.0.1"

if [ -f /usr/bin/kasm-profile-sync ] && [ -f /usr/bin/kasm-profile-sync-2 ]; then
    kasm_profile_sync_found=1
fi

# Set lang values
if [ "${LC_ALL}" != "en_US.UTF-8" ]; then
  export LANG=${LC_ALL}
  export LANGUAGE=${LC_ALL}
fi

# Enable XInput2 in Firefox for touch device support
export MOZ_USE_XINPUT2=1

# Enable AT-SPI accessibility bridge for GTK apps (e.g. Firefox) so touch input focus fixes work
export GNOME_ACCESSIBILITY=1
export GTK_MODULES=gail:atk-bridge

# Enable AT-SPI accessibility bridge for Qt, LibreOffice and Electron apps
export QT_ACCESSIBILITY=1
export QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1
export SAL_ACCESSIBILITY_ENABLED=1  # LibreOffice, forces its ATK bridge on
export KASM_A11Y_APP_ARGS="--force-renderer-accessibility"

# Dbus
export $(dbus-launch)

# dict to store processes
declare -A KASM_PROCS
declare -A LIMITED_LOG_AT LIMITED_LOG_SKIPPED
KASM_AUDIO_OUT_PID_FILE=/tmp/.kasm_audio_out.pid

# switch passwords to local variables
tmpval=$VNC_VIEW_ONLY_PW
unset VNC_VIEW_ONLY_PW
VNC_VIEW_ONLY_PW=$tmpval
tmpval=$VNC_PW
unset VNC_PW
VNC_PW=$tmpval

BUILD_ARCH=$(uname -p)
if [ -z ${KASM_PROFILE_CHUNK_SIZE} ]; then
  KASM_PROFILE_CHUNK_SIZE=100000
fi

STARTUP_COMPLETE=0

######## FUNCTION DECLARATIONS ##########

## print out help
function help (){
	echo "
		USAGE:

		OPTIONS:
		-w, --wait      (default) keeps the UI and the vncserver up until SIGINT or SIGTERM will received
		-s, --skip      skip the vnc startup and just execute the assigned command.
		                example: docker run kasmweb/core --skip bash
		-d, --debug     enables more detailed startup output
		                e.g. 'docker run kasmweb/core --debug bash'
		-h, --help      print out this help
		"
}

trap cleanup SIGINT SIGTERM SIGQUIT SIGHUP ERR

function pull_profile (){
	if [ ! -z "$KASM_PROFILE_LDR" ]; then
		if [ -z "$kasm_profile_sync_found" ]; then
			echo >&2 "Profile sync not available"
			sleep 3
			http_proxy="" https_proxy="" curl -k "https://${KASM_API_HOST}:${KASM_API_PORT}/api/set_kasm_session_status?token=${KASM_API_JWT}" -H 'Content-Type: application/json' -d '{"status": "running"}'
			return
		fi

		log "Downloading and unpacking user profile from object storage."
	fi

	# Check if KASM_PROFILE_LDR is set
	if [ -z "$KASM_PROFILE_LDR" ]; then
		log "KASM_PROFILE_LDR is not set."
		return
	fi

	set +e

	# Evaluate the value of KASM_PROFILE_LDR
	PROCESS_SYNC_EXIT_CODE=1
	case "$KASM_PROFILE_LDR" in
	0|1)
		log "KASM_PROFILE_LDR is set to $KASM_PROFILE_LDR: Running v1 S3 Persistent Profile Pull."
		if [[ $DEBUG == true ]]; then
			OUTPUT=$(http_proxy="" https_proxy="" /usr/bin/kasm-profile-sync --download /home/kasm-user --insecure --remote ${KASM_API_HOST} --port ${KASM_API_PORT} -c ${KASM_PROFILE_CHUNK_SIZE} --token ${KASM_API_JWT} --verbose 2>&1 )
		else
			OUTPUT=$(http_proxy="" https_proxy="" /usr/bin/kasm-profile-sync --download /home/kasm-user --insecure --remote ${KASM_API_HOST} --port ${KASM_API_PORT} -c ${KASM_PROFILE_CHUNK_SIZE} --token ${KASM_API_JWT} 2>&1 )
		fi
		PROCESS_SYNC_EXIT_CODE=$?

		# log output of profile sync
		while IFS= read -r line; do
			log "$line"
		done <<< "$OUTPUT"

		# Update the status of the container to running
		sleep 3
		http_proxy="" https_proxy="" curl -k "https://${KASM_API_HOST}:${KASM_API_PORT}/api/set_kasm_session_status?token=${KASM_API_JWT}" -H 'Content-Type: application/json' -d '{"status": "running"}'
		;;
	2)
		log "KASM_PROFILE_LDR is set to 2: Running v2 Storage Mapping Persistent Profile Pull."
        http_proxy="" https_proxy="" /usr/bin/kasm-profile-sync-2 --action pull --ignore-ssl --report-status
		PROCESS_SYNC_EXIT_CODE=$?
		;;
	*)
		log "Unexpected value for KASM_PROFILE_LDR: $KASM_PROFILE_LDR"
		;;
	esac

	set -e
	if (( PROCESS_SYNC_EXIT_CODE > 1 )); then
		log "Profile-sync failed with a non-recoverable error. See server side logs for more details." "ERROR"
		exit 1
	fi
	log "Profile load complete."

	# Reset the timer to prevent session recording monitor from exiting
	SECONDS=0
}

function profile_size_check(){
    if [ -z "$KASM_PROFILE_LDR" ]; then
        return
    fi

    if [[ "$KASM_PROFILE_LDR" == "1" || "$KASM_PROFILE_LDR" == "2" ]]; then
        while true; do
            sleep 60
			set +e
            OUTPUT=$(http_proxy="" https_proxy="" /usr/bin/kasm-profile-sync-2 --action status --ignore-ssl)
            STATUS=$?
			set -e

            if [ "$STATUS" -eq 1 ]; then
                LIMIT_MB=$(echo "$OUTPUT" | tail -n1 | grep -Po '\(\K[0-9, ]+(?= MB\))')
                notify-send "Profile Size Warning" "Your profile is nearing its size limit of ${LIMIT_MB}MB. Please consider cleaning up to avoid data loss." -i /usr/share/icons/ubuntu-mono-dark/apps/22/dropboxstatus-x.svg -t 57000
            elif [ "$STATUS" -eq 2 ]; then
                notify-send "Profile Size Exceeds Limit" "Your profile has exceeded its size limit. Changes will not be saved until the size is reduced." -i /usr/share/icons/ubuntu-mono-dark/apps/22/dropboxstatus-x.svg -t 57000
            fi

            if [ -f /tmp/.kasm_container_shutdown_failure ]; then
                notify-send "Profile Size" "Your profile failed to save. Contact your administrator for assistance." -i /usr/share/icons/ubuntu-mono-dark/apps/22/dropboxstatus-logo.svg -t 57000
            fi
        done
    else
        if [ ! -z "$KASM_PROFILE_SIZE_LIMIT" ]; then
            SIZE_CHECK_FAILED=false
            while true; do
                sleep 60
                CURRENT_SIZE=$(du -s $HOME | grep -Po '^\d+')
                SIZE_LIMIT_MB=$(echo "$KASM_PROFILE_SIZE_LIMIT / 1000" | bc)
                if [[ $CURRENT_SIZE -gt $KASM_PROFILE_SIZE_LIMIT ]]; then
                    notify-send "Profile Size Exceeds Limit" "Your home profile has exceeded the size limit of ${SIZE_LIMIT_MB}MB. Changes on your desktop will not be saved between sessions until you reduce the size of your profile." -i /usr/share/icons/ubuntu-mono-dark/apps/22/dropboxstatus-x.svg -t 57000
                    SIZE_CHECK_FAILED=true
                else
                    if [ "$SIZE_CHECK_FAILED" = true ]; then
                        SIZE_CHECK_FAILED=false
                        notify-send "Profile Size" "Your home profile size is now under the limit and will be saved when your session is terminated." -i /usr/share/icons/ubuntu-mono-dark/apps/22/dropboxstatus-logo.svg -t 57000
                    fi
                fi

                if [ -f /tmp/.kasm_container_shutdown_failure ]; then
                    notify-send "Profile Size" "Your profile failed to save. Contact your administrator for assistance." -i /usr/share/icons/ubuntu-mono-dark/apps/22/dropboxstatus-logo.svg -t 57000
                fi
            done
        fi
    fi
}

## correct forwarding of shutdown signal
function cleanup () {
    kill -s SIGTERM $!
    exit 0
}

function start_kasmvnc (){
	log "Starting KasmVNC"

	DISPLAY_NUM=$(echo $DISPLAY | grep -Po ':\d+')

	if [[ $STARTUP_COMPLETE == 0 ]]; then
	    vncserver -kill $DISPLAY &> $STARTUPDIR/vnc_startup.log \
	    || rm -rfv /tmp/.X*-lock /tmp/.X11-unix &> $STARTUPDIR/vnc_startup.log \
	    || echo "no locks present"
	fi

	rm -rf $HOME/.vnc/*.pid
	echo "exit 0" > $HOME/.vnc/xstartup
	chmod +x $HOME/.vnc/xstartup

	VNCOPTIONS="$VNCOPTIONS -select-de manual"

	if [[ ${KASM_SVC_PRINTER:-1} == 1 ]]; then
		VNCOPTIONS="$VNCOPTIONS -UnixRelay printer:/tmp/printer"
	fi

	if [[ ${KASM_SVC_SMARTCARD:-1} == 1 ]]; then
		VNCOPTIONS="$VNCOPTIONS -UnixRelay smartcard:${SMARTCARD_RELAY_SOCKET}"
	fi

	if [[ ${KASM_SVC_FIDO2:-0} == 1 ]]; then
		VNCOPTIONS="$VNCOPTIONS -UnixRelay fido2:/tmp/fido2"
	fi

	if [[ ${KASM_SVC_SSH_AGENT:-0} == 1 ]]; then
		VNCOPTIONS="$VNCOPTIONS -UnixRelay ssh_agent:/tmp/ssh_agent"

		export SSH_AUTH_SOCK="$KASM_SSH_AGENT_SOCK"

		# Must run before start_window_manager, or the DE clobbers the export
		# above for the entire session.
		disable_de_ssh_agent
	fi

	if [[ "${BUILD_ARCH}" =~ ^aarch64$ ]] && [[ -f /lib/aarch64-linux-gnu/libgcc_s.so.1 ]] ; then
		LD_PRELOAD=/lib/aarch64-linux-gnu/libgcc_s.so.1 vncserver $DISPLAY -depth $VNC_COL_DEPTH -geometry $VNC_RESOLUTION -websocketPort $NO_VNC_PORT -httpd ${KASM_VNC_PATH}/www -sslOnly -FrameRate=$MAX_FRAME_RATE -interface 0.0.0.0 -BlacklistThreshold=0 -FreeKeyMappings $VNCOPTIONS $KASM_SVC_SEND_CUT_TEXT $KASM_SVC_ACCEPT_CUT_TEXT
	else
		vncserver $DISPLAY -depth $VNC_COL_DEPTH -geometry $VNC_RESOLUTION -websocketPort $NO_VNC_PORT -httpd ${KASM_VNC_PATH}/www -sslOnly -FrameRate=$MAX_FRAME_RATE -interface 0.0.0.0 -BlacklistThreshold=0 -FreeKeyMappings $VNCOPTIONS $KASM_SVC_SEND_CUT_TEXT $KASM_SVC_ACCEPT_CUT_TEXT
	fi

	KASM_PROCS['kasmvnc']=$(cat $HOME/.vnc/*${DISPLAY_NUM}.pid)

	#Disable X11 Screensaver
	if [ "${DISTRO}" != "alpine" ]; then
		echo "Disabling X Screensaver Functionality"
		xset -dpms || true
		xset s off || true
		xset q || true
	else
		echo "Disabling of X Screensaver Functionality for $DISTRO is not required."
	fi

	if [[ $DEBUG == true ]]; then
	  echo -e "\n------------------ Started Websockify  ----------------------------"
	  echo "Websockify PID: ${KASM_PROCS['kasmvnc']}";
	fi
}

function start_window_manager (){
	echo -e "\n------------------ Xfce4 window manager startup------------------"
	if [ "${START_XFCE4}" == "1" ] || [ "${START_DE}" == "xfce4-session" ]; then
		if [ -n "$KASM_ENABLE_ZINK" ] && [ -n "$KASM_EGL_CARD" ] && [ -n "$KASM_RENDERD" ]; then
			echo "Starting XFCE with Zink"
			LIBGL_KOPPER_DRI2=1 MESA_LOADER_DRIVER_OVERRIDE=zink GALLIUM_DRIVER=zink DISPLAY=:1 /usr/bin/startxfce4 --replace &
		elif [ -f /opt/VirtualGL/bin/vglrun ] && [ ! -z "${KASM_EGL_CARD}" ] && [ ! -z "${KASM_RENDERD}" ] && [ -w "${KASM_RENDERD}" ] && [ -w "${KASM_EGL_CARD}" ] ; then
		echo "Starting XFCE with VirtualGL using EGL device ${KASM_EGL_CARD}"
			DISPLAY=:1 /opt/VirtualGL/bin/vglrun -d "${KASM_EGL_CARD}" /usr/bin/startxfce4 --replace &
		else
			echo "Starting XFCE"
			DISPLAY=:1 /usr/bin/startxfce4 --replace &
		fi
		KASM_PROCS['window_manager']=$!
	else
		echo "Skipping XFCE Startup"
	fi
        echo -e "\n------------------ Openbox window manager startup------------------"
        if [ "${START_DE}" == "openbox" ] ; then
		/usr/bin/openbox-session &
                KASM_PROCS['window_manager']=$!
        else
                echo "Skipping OpenBox Startup"
        fi
        echo -e "\n------------------ KDE window manager startup------------------"
        if [ "${START_DE}" == "kde5" ] ; then
                if [ -f /opt/VirtualGL/bin/vglrun ] && [ ! -z "${KASM_EGL_CARD}" ] && [ ! -z "${KASM_RENDERD}" ] && [ -w "${KASM_RENDERD}" ] && [ -w "${KASM_EGL_CARD}" ] ; then
                echo "Starting KDE with VirtualGL using EGL device ${KASM_EGL_CARD}"
                        DISPLAY=:1 KWIN_COMPOSE=N /opt/VirtualGL/bin/vglrun -d "${KASM_EGL_CARD}" /usr/bin/startplasma-x11 &
                else
                        echo "Starting KDE"
                        DISPLAY=:1 /usr/bin/startplasma-x11 &
                fi
                KASM_PROCS['window_manager']=$!
        else
                echo "Skipping KDE Startup"
        fi
}

function start_xfce_touch_fix (){
	if [ "${START_XFCE4}" == "1" ] || [ "${START_DE}" == "xfce4-session" ]; then
		if [ -d "$STARTUPDIR/xfce_touch_fix" ]; then
			log 'Starting xfce touch fix'
			find "$STARTUPDIR/xfce_touch_fix" -maxdepth 1 -type f -executable | while read -r bin; do
				DISPLAY=:1 "$bin" &
			done
		fi
	fi
}

# Logs the first event of a kind, then at most one every 5 minutes, so a crash loop
# does not post to the API every pass; skipped events still reach the container log.
function log_limited () {
	local key=$1 message=$2 now
	printf -v now '%(%s)T' -1
	if (( now - ${LIMITED_LOG_AT[$key]:-0} >= 300 )); then
		if (( ${LIMITED_LOG_SKIPPED[$key]:-0} > 0 )); then
			message="${message} (${LIMITED_LOG_SKIPPED[$key]} more since the last report)"
		fi
		log "$message" "WARNING"
		LIMITED_LOG_AT[$key]=$now
		LIMITED_LOG_SKIPPED[$key]=0
	else
		LIMITED_LOG_SKIPPED[$key]=$(( ${LIMITED_LOG_SKIPPED[$key]:-0} + 1 ))
		echo "$message"
	fi
}

function start_audio_out_websocket (){
	if [[ ${KASM_SVC_AUDIO:-1} == 1 ]]; then
		log 'Starting audio websocket server'
		$STARTUPDIR/jsmpeg/kasm_audio_out-linux kasmaudio 8081 4901 ${HOME}/.vnc/self.pem ${HOME}/.vnc/self.pem "kasm_user:$VNC_PW"  &

		KASM_PROCS['kasm_audio_out_websocket']=$!

		if [[ $DEBUG == true ]]; then
		  echo -e "\n------------------ Started Audio Out Websocket  ----------------------------"
		  echo "Kasm Audio Out Websocket PID: ${KASM_PROCS['kasm_audio_out_websocket']}";
		fi
	fi
}

# Naming the monitor keeps a new stream off a microphone that is the default source. Without a sink name,
# auto_null.monitor is used: if it is missing ffmpeg fails and is restarted, but never records a microphone.
function audio_out_source (){
	local sink
	sink=$(HOME=/var/run/pulse LC_ALL=C pactl info 2>/dev/null | sed -n 's/^Default Sink: //p') || true
	echo "${sink:-auto_null}.monitor"
}

function start_audio_out (){
	if [[ ${KASM_SVC_AUDIO:-1} == 1 ]]; then
		[[ ${1:-} == restart ]] || log 'Starting audio server'

        if [ "${START_PULSEAUDIO:-0}" == "1" ] ;
        then
            echo "Starting Pulse"
            HOME=/var/run/pulse pulseaudio --start
        fi

		if [[ $DEBUG == true ]]; then
			echo 'Starting audio service in debug mode'
			HOME=/var/run/pulse no_proxy=127.0.0.1 ffmpeg -v verbose -f pulse -fragment_size ${PULSEAUDIO_FRAGMENT_SIZE:-2000} -ar 44100 -i "$(audio_out_source)" -f mpegts -correct_ts_overflow 0 -codec:a mp2 -b:a 128k -ac 1 -muxdelay 0.001 http://127.0.0.1:8081/kasmaudio &
			KASM_PROCS['kasm_audio_out']=$!
		else
			echo 'Starting audio service'
			HOME=/var/run/pulse no_proxy=127.0.0.1 ffmpeg -nostats -loglevel error -f pulse -fragment_size ${PULSEAUDIO_FRAGMENT_SIZE:-2000} -ar 44100 -i "$(audio_out_source)" -f mpegts -correct_ts_overflow 0 -codec:a mp2 -b:a 128k -ac 1 -muxdelay 0.001 http://127.0.0.1:8081/kasmaudio < /dev/null &
			KASM_PROCS['kasm_audio_out']=$!
			echo -e "\n------------------ Started Audio Out  ----------------------------"
			echo "Kasm Audio Out PID: ${KASM_PROCS['kasm_audio_out']}";
		fi
		{ echo "${KASM_PROCS['kasm_audio_out']}" > "$KASM_AUDIO_OUT_PID_FILE"; } 2>/dev/null || true
	fi
}

# A killed wrapper can leave its children holding the port and the virtual_mic pipe, so a new server would fail to bind.
# openSUSE runs the server as kasm_audio_input_server.bin behind a wrapper of the original name.
function stop_audio_in_leftovers (){
	local pattern='^[^ ]*/kasm_audio_input_server(\.bin)? --ssl' signal i
	for signal in TERM KILL; do
		pkill -"$signal" -f "$pattern" 2>/dev/null || true
		for i in {1..10}; do
			pgrep -f "$pattern" > /dev/null || return 0
			sleep 0.5
		done
	done
}

function start_audio_in (){
	if [[ ${KASM_SVC_AUDIO_INPUT:-1} == 1 ]]; then
		[[ ${1:-} == restart ]] || log 'Starting audio input server'
		$STARTUPDIR/audio_input/kasm_audio_input_server --ssl --auth-token "kasm_user:$VNC_PW" --cert ${HOME}/.vnc/self.pem --certkey ${HOME}/.vnc/self.pem &

		KASM_PROCS['kasm_audio_in']=$!

		if [[ $DEBUG == true ]]; then
			echo -e "\n------------------ Started Audio Out Websocket  ----------------------------"
			echo "Kasm Audio In PID: ${KASM_PROCS['kasm_audio_in']}";
		fi
	fi
}

function start_upload (){
	if [[ ${KASM_SVC_UPLOADS:-1} == 1 ]]; then
		log 'Starting upload server'
		$STARTUPDIR/upload_server/kasm_upload_server --ssl --auth-token "kasm_user:$VNC_PW" --port 4902 --upload_dir ${HOME}/Uploads &

		KASM_PROCS['upload_server']=$!

		if [[ $DEBUG == true ]]; then
			echo -e "\n------------------ Started Upload Server  ----------------------------"
			echo "Upload Server PID: ${KASM_PROCS['upload_server']}";
		fi
	fi
}

function start_gamepad (){
	if [[ ${KASM_SVC_GAMEPAD:-1} == 1 ]]; then
		log 'Starting gamepad server'
		$STARTUPDIR/gamepad/kasm_gamepad_server --ssl --auth-token "kasm_user:$VNC_PW" --cert ${HOME}/.vnc/self.pem --certkey ${HOME}/.vnc/self.pem &

		KASM_PROCS['kasm_gamepad']=$!

		if [[ $DEBUG == true ]]; then
			echo -e "\n------------------ Started Gamepad Websocket  ----------------------------"
			echo "Kasm Gamepad PID: ${KASM_PROCS['kasm_gamepad']}";
		fi
	fi
}

function start_webcam (){
	if [[ ${KASM_SVC_WEBCAM:-1} == 1 ]] && [[ -e /dev/video0 ]]; then
		log 'Starting webcam server'
                if [[ $DEBUG == true ]]; then
			$STARTUPDIR/webcam/kasm_webcam_server --debug --port 4905 --ssl --cert ${HOME}/.vnc/self.pem --certkey ${HOME}/.vnc/self.pem &
		else
			$STARTUPDIR/webcam/kasm_webcam_server --port 4905 --ssl --cert ${HOME}/.vnc/self.pem --certkey ${HOME}/.vnc/self.pem &
		fi

		KASM_PROCS['kasm_webcam']=$!

		if [[ $DEBUG == true ]]; then
			echo -e "\n------------------ Started Webcam Websocket  ----------------------------"
			echo "Kasm Webcam PID: ${KASM_PROCS['kasm_webcam']}";
		fi
	fi
}

function start_printer (){
		if [[ ${KASM_SVC_PRINTER:-1} == 1 ]]; then
			log 'Starting printer service'
            if [[ $DEBUG == true ]]; then
			    $STARTUPDIR/printer/kasm_printer_service --debug --directory $HOME/PDF --relay /tmp/printer &
		    else
			    $STARTUPDIR/printer/kasm_printer_service --directory $HOME/PDF --relay /tmp/printer &
		    fi

		KASM_PROCS['kasm_printer']=$!

		if [[ $DEBUG == true ]]; then
			echo -e "\n------------------ Started Printer Service  ----------------------------"
			echo "Kasm Printer PID: ${KASM_PROCS['kasm_printer']}";
		fi
	fi
}

function wait_on_printer (){
    # Wait for cups and the printer device to be created
    if [[ ${KASM_SVC_PRINTER:-1} == 1 && ${KASM_PRINTER_WAIT:-0} == 1 ]]; then
        log 'Waiting on printer service to be ready'
        /usr/bin/printer_ready
        log 'Printer is ready'
    fi
}

function start_pcscd (){
	if [[ ${KASM_SVC_SMARTCARD:-1} == 1 ]]; then
		log 'Starting pcscd'
		if [[ $DEBUG == true ]]; then
			pcscd --foreground --apdu --debug &
		else
			pcscd --foreground --apdu &
		fi

		KASM_PROCS['pcscd']=$!

		if [[ $DEBUG == true ]]; then
			echo -e "\n------------------ Started PC/SC daemon  ----------------------------"
			echo "PC/SC daemon PID: ${KASM_PROCS['pcscd']}";
		fi
	fi
}

function start_smartcard (){
	if [[ ${KASM_SVC_SMARTCARD:-1} == 1 ]]; then
		log 'Starting smartcard service'

		if [[ $DEBUG == true ]]; then
				$STARTUPDIR/smartcard/kasm_smartcard_bridge --relay-socket "${SMARTCARD_RELAY_SOCKET}" --debug &
		else
				$STARTUPDIR/smartcard/kasm_smartcard_bridge --relay-socket "${SMARTCARD_RELAY_SOCKET}" &
		fi

		KASM_PROCS['kasm_smartcard']=$!

		if [[ $DEBUG == true ]]; then
			echo -e "\n------------------ Started Smartcard Service  ----------------------------"
			echo "Kasm Smartcard PID: ${KASM_PROCS['kasm_smartcard']}";
		fi
	fi
}

function disable_de_ssh_agent (){
	local session_xml="$HOME/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-session.xml"
	local startup_block='  <property name="startup" type="empty">\n    <property name="ssh-agent" type="empty">\n      <property name="enabled" type="bool" value="false"/>\n    </property>\n    <property name="gpg-agent" type="empty">\n      <property name="enabled" type="bool" value="false"/>\n    </property>\n  </property>'

	if ! mkdir -p "$(dirname "$session_xml")"; then
		log "Failed to create xfce4 config directory" "WARNING"
		return
	fi

	# Most distro trees in this repo ship no xfce4-session.xml at all and run
	# purely on upstream defaults, so creating the file is the common path.
	if [ ! -f "$session_xml" ]; then
		log 'Disabling DE ssh-agent: creating xfce4-session config'
		{
			echo '<?xml version="1.0" encoding="UTF-8"?>'
			echo '<channel name="xfce4-session" version="1.0">'
			printf '%b\n' "$startup_block"
			echo '</channel>'
		} > "$session_xml"
		return
	fi

	# Pull the 'enabled' value out of the ssh-agent property if it is already
	# present,
	local ssh_agent_enabled
	ssh_agent_enabled=$(awk '
		/name="ssh-agent"/ { in_ssh_agent = 1 }
		in_ssh_agent && /name="enabled"/ {
			if (match($0, /value="[a-z]+"/))
				print substr($0, RSTART + 7, RLENGTH - 8)
			exit
		}' "$session_xml")

	if [ "$ssh_agent_enabled" == "false" ]; then
		return
	fi

	if [ -n "$ssh_agent_enabled" ] || grep -q '<property name="startup"' "$session_xml"; then
		log "Not disabling DE ssh-agent: $session_xml already manages the 'startup' property. The DE may override SSH_AUTH_SOCK." "WARNING"
		return
	fi

	log 'Disabling DE ssh-agent in existing xfce4-session config'
	if ! sed -i "s|</channel>|$startup_block\n</channel>|" "$session_xml"; then
		log "Failed to modify xfce4-session config, DE ssh-agent may override SSH_AUTH_SOCK" "WARNING"
	fi
}

function start_ssh_agent (){
	if [[ ${KASM_SVC_SSH_AGENT:-0} == 1 ]]; then
		if [ ! -f "$STARTUPDIR/ssh_agent/kasm_ssh_agent_bridge" ]; then
			log 'SSH-agent bridge binary not found, skipping ssh-agent forwarding' 'WARNING'
			return
		fi

		log 'Starting ssh-agent forwarding bridge'

		mkdir -p "$KASM_SSH_AGENT_DIR"
		chmod 700 "$KASM_SSH_AGENT_DIR"

		if [[ $DEBUG == true ]]; then
				$STARTUPDIR/ssh_agent/kasm_ssh_agent_bridge --agent-socket "$KASM_SSH_AGENT_SOCK" --debug &
		else
				$STARTUPDIR/ssh_agent/kasm_ssh_agent_bridge --agent-socket "$KASM_SSH_AGENT_SOCK" &
		fi

		KASM_PROCS['kasm_ssh_agent']=$!

		if [[ $DEBUG == true ]]; then
			echo -e "\n------------------ Started SSH-agent Bridge  ----------------------------"
			echo "Kasm SSH-agent Bridge PID: ${KASM_PROCS['kasm_ssh_agent']}";
		fi
	fi
}

function wait_on_smartcard (){
	if [[ ${KASM_SVC_SMARTCARD:-1} == 1 && ${KASM_SMARTCARD_WAIT:-0} == 1 ]]; then
		log 'Waiting on smartcard service to be ready'
		/usr/bin/smartcard_ready
		log 'Smartcard is ready'
	fi
}

function custom_startup (){
	custom_startup_script=/dockerstartup/custom_startup.sh
	if [ -f "$custom_startup_script" ]; then
		if [ ! -x "$custom_startup_script" ]; then
			echo "${custom_startup_script}: not executable, exiting"
			exit 1
		fi

		"$custom_startup_script" &
		KASM_PROCS['custom_startup']=$!
		log "Executed custom startup script."
	fi
}

function ensure_audio_out_on_monitor () {
	# pactl output is parsed with LC_ALL=C because session languages translate its labels.
	# ffmpeg's stream has no saved device, so PulseAudio moves it to each new default source
	# (virtual_mic once a microphone connects). A pactl move saves the device for the session.
	local pid stream id index source sink
	read -r pid 2>/dev/null < "$KASM_AUDIO_OUT_PID_FILE" || return 0
	[[ -n $pid ]] || return 0
	stream=$(HOME=/var/run/pulse LC_ALL=C pactl list source-outputs 2>/dev/null | awk -v pid="$pid" '
		/^Source Output #/ {id = substr($3, 2)}
		/^\tSource: / {index_ = $2}
		!found && $0 ~ "application.process.id = \"" pid "\"" {found = id " " index_}
		END {if (found) print found}') || return 0
	read -r id index <<< "$stream"
	[[ -n $id && -n $index ]] || return 0
	source=$(HOME=/var/run/pulse pactl list sources short 2>/dev/null | awk -v i="$index" '$1 == i {print $2}') || return 0
	[[ -n $source && $source != *.monitor ]] || return 0
	sink=$(HOME=/var/run/pulse LC_ALL=C pactl info 2>/dev/null | sed -n 's/^Default Sink: //p') || return 0
	[[ -n $sink ]] || return 0
	if HOME=/var/run/pulse pactl move-source-output "$id" "${sink}.monitor" 2>/dev/null; then
		log_limited audio_out_move "Audio out stream was recording ${source}, moved it to ${sink}.monitor"
	fi
}

# Runs the check on PulseAudio events: polling it each loop pass would start several processes per pass.
function start_audio_out_watch (){
	if [[ ${KASM_SVC_AUDIO:-1} == 1 && ${KASM_SVC_AUDIO_INPUT:-1} == 1 ]]; then
		(
			set -o pipefail
			until HOME=/var/run/pulse pactl info > /dev/null 2>&1; do sleep 1; done
			HOME=/var/run/pulse LC_ALL=C pactl subscribe 2>/dev/null | {
				ensure_audio_out_on_monitor
				while read -r event; do
					case $event in
						*" on source-output "*|*" on source "*|*" on server"*) ensure_audio_out_on_monitor ;;
					esac
				done
			}
		) &
		KASM_PROCS['kasm_audio_out_watch']=$!
	fi
}

function ensure_recorder_running () {
    if [[ ${KASM_SVC_RECORDER:-0} != 1 ]]; then
        return
    fi

    local kasm_recorder_process="/dockerstartup/recorder/kasm_recorder_service"
    local kasm_recorder_ack="/tmp/kasm_recorder.ack"

	if [[ -f "$kasm_recorder_ack" ]]; then
        local ack_user=$(stat -c '%U' $kasm_recorder_ack)
        if [[ "$ack_user" == "kasm-recorder" ]]; then
            SECONDS=0  #SECONDS is a built in bash variable that is incremented approximately every second
            kasm_recorder_pid=""
        fi
    fi

    local recorder_pid=$(pgrep -f "^$kasm_recorder_process") || true

    if [[ -z $kasm_recorder_pid ]]; then
        # This leverages the outside while loop that calls this function to provider checking ever x seconds.
        if [[ -z $recorder_pid ]] && (( $SECONDS > 15 )); then
            log "$kasm_recorder_process: not started, exiting" "ERROR"
            exit 0
        fi

        kasm_recorder_pid=$recorder_pid
    else
        if [[ -z $recorder_pid ]]; then
            log "$kasm_recorder_process: not running, exiting" "ERROR"
            exit 0
        fi

        recorder_user=$(ps -p $recorder_pid -o user=)
        if [[ $recorder_user != "kasm-recorder" ]]; then
            log "$kasm_recorder_process: not running as kasm-recorder, exiting" "ERROR"
            exit 0
        fi
    fi
}

function ensure_recorder_terminates_gracefully () {
  local kasm_recorder_process="/dockerstartup/recorder/kasm_recorder_service"

  while true
  do
    recorder_pid=$(pgrep -f "$kasm_recorder_process") || true
    if [[ -z $recorder_pid ]]; then
      break
    fi

    sleep 1
  done
}

function wait_for_egress_signal() {
	egress_file="/dockerstartup/.egress_status"

	while [ ! -f "$egress_file" ]; do
		sleep 1
	done

	egress_status=$(cat $egress_file)

	if [ "$egress_status" == "ready" ]; then
		return
	fi

	if [ "$egress_status" == "error" ]; then
		echo "Failed to establish egress gateway. Exiting..."
		exit 0
	fi
}

function wait_for_network_devices() {
	while true; do
		interfaces=$(ip -o link show | awk '!/lo:/ && !/tun/' | awk -F: '/^[0-9]+: / {print $2}' | awk '{print $1}' | sed 's/@.*//')
		if [ -z "$interfaces" ]; then
			sleep 1
			continue
		fi

		for interface in $interfaces; do
			# ignore eth* interfaces if egress gateway is enabled
			if [[ $interface == eth* && -z $KASM_SVC_EGRESS ]]; then
					return
			fi

			if [[ $interface == k-p-* ]]; then
				wait_for_egress_signal

				if [ -z "$KASM_PROFILE_LDR" ]; then
					http_proxy="" https_proxy="" curl -k "https://${KASM_API_HOST}:${KASM_API_PORT}/api/set_kasm_session_status?token=${KASM_API_JWT}" -H 'Content-Type: application/json' -d '{"status": "running"}'
				fi

				return
			fi
		done

		sleep 1
	done
}

############ END FUNCTION DECLARATIONS ###########

if [[ $1 =~ -h|--help ]]; then
    help
    exit 0
fi

if [[ ${KASM_DEBUG:-0} == 1 ]]; then
    echo -e "\n\n------------------ DEBUG KASM STARTUP -----------------"
    export DEBUG=true
    set -x
fi

# wait for any network interface other than loopback to be up
# this is necessary because containers with egress gateways
# have a custom network interface setup that might not be ready
wait_for_network_devices

# Syncronize user-space loaded persistent profiles
pull_profile

# should also source $STARTUPDIR/generate_container_user
if [ -f $HOME/.bashrc ]; then
    source $HOME/.bashrc
fi

## resolve_vnc_connection
VNC_IP=$(hostname -i)
if [[ $DEBUG == true ]]; then
    echo "IP Address used for external bind: $VNC_IP"
fi

# Create cert for KasmVNC
mkdir -p ${HOME}/.vnc
openssl req -x509 -nodes -days 3650 -newkey rsa:2048 -keyout ${HOME}/.vnc/self.pem -out ${HOME}/.vnc/self.pem -subj "/C=US/ST=VA/L=None/O=None/OU=DoFu/CN=kasm/emailAddress=none@none.none"

# first entry is control, second is view (if only one is valid for both)
mkdir -p "$HOME/.vnc"
PASSWD_PATH="$HOME/.kasmpasswd"
if [[ -f $PASSWD_PATH ]]; then
    echo -e "\n---------  purging existing VNC password settings  ---------"
    rm -f $PASSWD_PATH
fi

echo -e "${VNC_PW}\n${VNC_PW}\n" | kasmvncpasswd -u kasm_user -wo
echo -e "${VNC_PW}\n${VNC_PW}\n" | kasmvncpasswd -u kasm_viewer -r
chmod 600 $PASSWD_PATH


# smartcard relay socket: a 0700 directory with an unpredictable name, so other
# local users can't bind the path before KasmVNC does or connect to it
if [[ ${KASM_SVC_SMARTCARD:-1} == 1 ]]; then
    SMARTCARD_RUN_DIR=$(mktemp -d /tmp/kasm-smartcard.XXXXXXXX)
    SMARTCARD_RELAY_SOCKET="${SMARTCARD_RUN_DIR}/relay.sock"
fi

# start processes
wait_on_printer
wait_on_smartcard
start_kasmvnc
start_ssh_agent
start_window_manager
start_xfce_touch_fix
start_audio_out_websocket
start_audio_out
start_audio_in
start_audio_out_watch
start_upload
start_gamepad
profile_size_check &
start_webcam
start_printer
start_pcscd
start_smartcard

STARTUP_COMPLETE=1


## log connect options
echo -e "\n\n------------------ KasmVNC environment started ------------------"

# tail vncserver logs
tail -f $HOME/.vnc/*$DISPLAY.log &

KASMIP=$(hostname -i)
log "Kasm User ${KASM_USER}(${KASM_USER_ID}) started container id ${HOSTNAME} with local IP address ${KASMIP}" "INFO"

# start custom startup script
custom_startup

# Monitor Kasm Services
sleep 3
while :
do
	for process in "${!KASM_PROCS[@]}"; do
		if ! kill -0 "${KASM_PROCS[$process]}" ; then

			# If DLP Policy is set to fail secure, default is to be resilient
			if [[ ${DLP_PROCESS_FAIL_SECURE:-0} == 1 ]]; then
				log "DLP Policy violation, exiting container" "ERROR"
				exit 1
			fi

			case $process in
				kasmvnc)
					if [ "$KASMVNC_AUTO_RECOVER" = true ] ; then
						log "KasmVNC crashed, restarting" "WARNING"
						start_kasmvnc
					else
						log "KasmVNC crashed, exiting container" "ERROR"
						exit 1
					fi
					;;
				window_manager)
					log "Window manager crashed, restarting" "WARNING"

					if [[ ${KASM_SVC_RECORDER:-0} == 1 ]]; then
						log "Waiting for recorder service to upload all pending recordings"
						ensure_recorder_terminates_gracefully
						log "Recorder service has terminated, exiting container" "ERROR"
						exit 1
					fi

					start_window_manager
					start_xfce_touch_fix
					;;
				kasm_audio_out_websocket)
					echo "Restarting Audio Out Websocket Service"
					start_audio_out_websocket
					;;
				kasm_audio_out)
					exit_code=0; wait "${KASM_PROCS[$process]}" || exit_code=$?
					log_limited kasm_audio_out "Audio out stream exited with code ${exit_code}, restarting"
					start_audio_out restart
					;;
				kasm_audio_out_watch)
					exit_code=0; wait "${KASM_PROCS[$process]}" || exit_code=$?
					log_limited kasm_audio_out_watch "Audio out watcher exited with code ${exit_code}, restarting"
					start_audio_out_watch
					;;
				kasm_audio_in)
					exit_code=0; wait "${KASM_PROCS[$process]}" || exit_code=$?
					log_limited kasm_audio_in "Audio input server exited with code ${exit_code}, restarting"
					stop_audio_in_leftovers
					start_audio_in restart
					;;
				upload_server)
					echo "Restarting Upload Service"
					# TODO: This will only work if both processes are killed, requires more work
					start_upload
					;;
				kasm_gamepad)
					echo "Gamepad Service Failed"
					# TODO: Needs work in python project to support auto restart
					# start_gamepad
					;;
				kasm_webcam)
					echo "Webcam Service Failed"
					# TODO: Needs work in python project to support auto restart
					start_webcam
					;;
				kasm_printer)
					echo "Printer Service Failed"
					# TODO: Needs work in python project to support auto restart
					start_printer
					;;
				pcscd)
					echo "PC/SC daemon Failed"
					start_pcscd
					;;
				kasm_smartcard)
					echo "Smartcard Service Failed"
					start_smartcard
					;;
				kasm_ssh_agent)
					echo "SSH-agent Bridge Failed"
					start_ssh_agent
					;;
				custom_script)
					echo "The custom startup script exited."
					# custom startup scripts track the target process on their own, they should not exit
					custom_startup
					;;
				*)
					echo "Unknown Service: $process"
					;;
			esac
		fi
	done

	ensure_recorder_running

	sleep 3
done


log "Exiting Kasm container"

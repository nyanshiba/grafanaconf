#!/bin/bash
set -o pipefail
# https://stackoverflow.com/a/52012231

sensor_id="0F FF" # Sensor 4095 (hex)
loki_url="http://loki.home.arpa:3100/loki/api/v1/push"

# co2-api の設定に合わせる。
loki_job="as1s" # LOKI_QUERY={job="as1s"}
field_co2="co2"
field_temp="temp"
field_hum="hum"
field_time="ts"

(cat <<'END' | /usr/bin/expect

    set prompt {bluetoothctl.*> }
    set timeout 15

    proc fail {msg} {
        puts stderr $msg
        exit 1
    }

    spawn -noecho bluetoothctl
    expect -re "$prompt" {} eof { fail "bluetoothctl exited at startup" } timeout { fail "bluetoothctl startup timeout" }
    send "menu monitor\r"
    expect -re "$prompt" {} eof { fail "bluetoothctl exited in menu monitor" } timeout { fail "menu monitor timeout" }
    send "add-or-pattern 0 255 6509\r"
    expect -re {Advertisement Monitor .* added} {} eof { fail "bluetoothctl exited in add-or-pattern" } timeout { fail "add-or-pattern timeout" }

    trap {
        set timeout 5
        expect -re $prompt
        send "remove-pattern all\r"
        expect -re $prompt
        send "quit\r"
        expect eof
        exit 0
    } {SIGINT SIGTERM SIGHUP}

    set timeout -1
    expect eof { fail "bluetoothctl exited unexpectedly" }

END
# low battery warning: a1 sensor_id 00 02 a3 07 d7 09 40 00 3c 01 2d
# fully charged      : a1 sensor_id 01 02 b1 07 c8 08 ec 00 0a 01 80
) | grep -oP --line-buffered "a1 $sensor_id 0\d \K(\w+\s){10}" | while read -r bytes; do
    # rate limit based on CO2
    if [ "${bytes:0:5}" != "${prev_bytes:0:5}" ]; then
        epoch_time=$(date +%s%N)
        observed_at=$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)

        air_list=()
        i=0

        for byte in $bytes; do
            if [ $i = 1 ]; then
                air_list+=($((16#$prev_byte$byte)))
                i=0
            else
                prev_byte=$byte
                i=1
            fi
        done

        celsius_temp=`echo ${air_list[1]} | sed 's/..$/.&/'`
        humidity=`echo ${air_list[2]} | sed 's/..$/.&/'`

        # cf. https://komoriss.com/relative-humidity-volumetric-humidity/
        e=$(awk "BEGIN {print 6.1078 * (10 ^ ((7.5 * $celsius_temp) / (237.3 + $celsius_temp)))}")
        a=$(awk "BEGIN {print (217 * $e) / ($celsius_temp + 273.15)}")
        volumetric_humidity=$(awk "BEGIN {print $a * ($humidity / 100)}")

        batteryraw=`echo "$bytes" | sed 's/.* //'`
        battery=`echo $(((0x$batteryraw * 0x64) >> 7))`

        json_line=$(printf '{"%s":"%s","%s":%s,"%s":%s,"%s":%s,"volumetric_humidity":%s,"battery":%s}' \
            "$field_time" "$observed_at" \
            "$field_co2" "${air_list[0]}" \
            "$field_temp" "$celsius_temp" \
            "$field_hum" "$humidity" \
            "$volumetric_humidity" "$battery")
        escaped_json_line=${json_line//\\/\\\\}
        escaped_json_line=${escaped_json_line//\"/\\\"}

        json_payload=$(cat <<EOF
{
  "streams": [
    {
      "stream": {
        "job": "$loki_job",
        "sensor_id": "$sensor_id"
      },
      "values": [
        [ "$epoch_time", "$escaped_json_line" ]
      ]
    }
  ]
}
EOF
        )
        curl -X POST -H "Content-Type: application/json" -d "$json_payload" "$loki_url"

        prev_bytes=$bytes
    fi
done

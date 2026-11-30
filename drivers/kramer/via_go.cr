require "html"
require "placeos-driver"
require "placeos-driver/interface/device_info"
require "telnet"

# https://k.kramerav.com/downloads/manuals/kramer_via_api_commands.pdf
class Kramer::ViaGo < PlaceOS::Driver
  include Interface::DeviceInfo

  tcp_port 9982
  descriptive_name "Kramer VIA GO"
  generic_name :Presentation
  description "Configure the VIA API username and password. For TCP port 9982, select Non-Secure under VIA Settings > Advanced > API Settings Command."

  default_settings({
    username: "su",
    password: "supass",

    # Remove the underscore prefix to enable scheduled reboots.
    _reboot_cron:     "0 3 * * 0",
    _reboot_timezone: "Australia/Sydney",
  })

  private enum Command
    Login
    GetSerialNo
    GetVersion
    GetMacAdd
    IpInfo
    Reboot
  end

  private LOGIN_SUCCESS  = /\ALogin Successful\b/i
  private NOT_AUTHORIZED = "Error12"
  private PASSWORD_TAG   = "<Pwd>"

  @request_lock = Mutex.new
  @authenticated_credentials : Tuple(String, String)? = nil
  @reboot_task : PlaceOS::Driver::Proxy::Scheduler::TaskWrapper? = nil

  def on_load
    reset_telnet
    on_update
  end

  def on_update
    schedule_reboot if queue.online
  end

  def connected
    schedule_reboot
  end

  def disconnected
    @authenticated_credentials = nil
    @reboot_task = nil
    reset_telnet
    schedule.clear
    queue.clear(true)
  end

  def received(data, task) : Nil
    # The Telnet preprocessor logs unsolicited payloads such as the greeting.
  end

  def device_info : Descriptor
    serial = request(Command::GetSerialNo)
    firmware = request(Command::GetVersion)
    mac_address = request(Command::GetMacAdd)

    # IpInfo uses labeled fields and older responses can omit Host.
    network = request(Command::IpInfo).split('|')
    ip_address = network.first.lchop("IP:").strip.presence || config.ip
    hostname = network.find(&.starts_with?("Host:")).try(&.lchop("Host:").strip.presence)

    Descriptor.new(
      make: "Kramer",
      model: "VIA GO",
      serial: serial,
      firmware: firmware,
      mac_address: mac_address,
      ip_address: ip_address,
      hostname: hostname,
    )
  end

  @[Security(Level::Support)]
  def reboot : Bool
    # A reboot may close the connection before its acknowledgement arrives.
    raise "VIA reboot was not acknowledged" unless request(Command::Reboot, name: "reboot", retries: 0) == "1"
    true
  end

  private def reset_telnet : Nil
    # The login acknowledgement includes a bare LF before the final CRLF.
    transport.tokenizer = Tokenizer.new("\r\n")
    telnet = Telnet.new { |response| transport.send(response) }
    tag_match = 0
    redact_password = false
    transport.pre_processor do |bytes|
      data = telnet.buffer(bytes)
      unless data.empty?
        # An echoed login can span reads. Track the password tag across them.
        visible = String.build do |io|
          data.each do |byte|
            if redact_password
              next unless byte == '<'.ord
              redact_password = false
            end

            io.write_byte(byte)
            if byte == PASSWORD_TAG.byte_at(tag_match)
              tag_match += 1
              if tag_match == PASSWORD_TAG.bytesize
                io << "[redacted]"
                redact_password = true
                tag_match = 0
              end
            else
              tag_match = byte == '<'.ord ? 1 : 0
            end
          end
        end
        logger.debug { "device sent: #{visible.inspect}" }
      end
      data
    end
  end

  private def schedule_reboot : Nil
    @reboot_task.try(&.cancel)
    @reboot_task = nil

    cron = setting?(String, :reboot_cron).presence
    return unless cron

    timezone = setting?(String, :reboot_timezone).presence || "Australia/Sydney"
    begin
      location = Time::Location.load(timezone)
    rescue error
      logger.error(exception: error) { "unknown reboot_timezone #{timezone.inspect}, ignoring reboot schedule" }
      return
    end

    begin
      reboot_task = nil
      reboot_task = @reboot_task = schedule.cron(cron, location) do
        sleep rand(5000).milliseconds
        reboot if @reboot_task == reboot_task && queue.online
      end
      logger.info { "reboot scheduled: #{cron} (#{timezone})" }
    rescue error
      logger.error(exception: error) { "invalid reboot_cron #{cron.inspect}" }
    end
  end

  private def request(command : Command, **options) : String
    @request_lock.synchronize do
      credentials = {setting(String, :username), setting(String, :password)}
      authenticate(credentials)
      task = exchange(command, credentials[0], **options)

      if task.state.abort? && task.payload == NOT_AUTHORIZED
        authenticate(credentials)
        task = exchange(command, credentials[0], **options)
      end

      result(command, task)
    end
  end

  private def authenticate(credentials : Tuple(String, String)) : Nil
    return if @authenticated_credentials == credentials

    @authenticated_credentials = nil
    username, password = credentials
    result(Command::Login, exchange(Command::Login, username, password))
    @authenticated_credentials = credentials
  end

  private def exchange(command : Command, username : String, password : String = "", **options) : Task
    raise "VIA transport is offline" unless queue.online

    xml = String.build do |io|
      io << "<P><UN>" << HTML.escape(username) << "</UN><Pwd>" << HTML.escape(password)
      io << "</Pwd><Cmd>" << command << "</Cmd>"
      (1..10).each { |index| io << "<P" << index << "></P" << index << '>' }
      io << "</P>\r\n"
    end

    prefix = "#{command}|"
    send(xml, **options) do |data, task|
      data = String.new(data)
      data.each_line do |line|
        # An unterminated greeting can prefix the login response.
        response = line.strip.lchop("Login:").strip
        next unless response.valid_encoding?

        if response.matches?(/\AError\d+\z/)
          @authenticated_credentials = nil if response == NOT_AUTHORIZED
          task.abort(response)
        elsif command.login?
          task.success(response) if response.matches?(LOGIN_SUCCESS)
        elsif command.ip_info?
          task.success(response) if response.starts_with?("IP:")
        elsif response.starts_with?(prefix)
          if value = response.lchop(prefix).strip.presence
            task.success(value)
          else
            task.abort("empty response")
          end
        end
        break unless task.state.unknown?
      end
    end.get(true)
  end

  private def result(command : Command, task : Task) : String
    raise "VIA #{command} failed: #{task.payload}" unless task.state.success?
    JSON.parse(task.payload).as_s
  end
end

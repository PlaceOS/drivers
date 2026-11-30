require "placeos-driver/spec"
require "placeos-driver/interface/device_info"

private def via_command(command, username = "su", password = "")
  "<P><UN>#{username}</UN><Pwd>#{password}</Pwd><Cmd>#{command}</Cmd>" \
  "<P1></P1><P2></P2><P3></P3><P4></P4><P5></P5><P6></P6><P7></P7><P8></P8><P9></P9><P10></P10></P>\r\n"
end

DriverSpecs.mock_driver "Kramer::ViaGo" do
  it "authenticates and publishes device info from the VIA GO" do
    # Ask the client for a terminal type, an option the driver declines.
    transmit(Bytes[255, 253, 24])
    should_send(Bytes[255, 252, 24])
    transmit("Login\r\n")

    # The DeviceInfo interface schedules the first poll after connecting.
    should_send(via_command("Login", password: "supass"), 12.seconds)
    responds("Login Successful.\n")
    responds("Now Please send a command:\r\n")

    should_send(via_command("GetSerialNo"))
    responds("MediaStatus|UP|1\r\nGetSerialNo|1234-5678-90-1234-")
    responds("5678\r")
    responds("\n")
    should_send(via_command("GetVersion"))
    responds("GetVersion|2.1.0217.842\r\n")
    should_send(via_command("GetMacAdd"))
    responds("GetMacAdd|00:11:22:33:44:55\r\n")
    should_send(via_command("IpInfo"))
    responds("IP:192.168.100.111|SUB:255.255.255.0|GAT:192.168.100.3|DNS:192.168.100.3 , 8.8.8.8|Host:FC-23-111\r\n")

    info = PlaceOS::Driver::Interface::DeviceInfo::Descriptor.from_json(status[:device_info].to_json)
    info.make.should eq("Kramer")
    info.model.should eq("VIA GO")
    info.serial.should eq("1234-5678-90-1234-5678")
    info.firmware.should eq("2.1.0217.842")
    info.mac_address.should eq("00:11:22:33:44:55")
    info.ip_address.should eq("192.168.100.111")
    info.hostname.should eq("FC-23-111")
  end

  it "logs in again after an explicit authorization rejection and acknowledges reboot" do
    reboot = exec(:reboot)
    should_send(via_command("Reboot"))
    responds("Error12\r\n")

    should_send(via_command("Login", password: "supass"))
    responds("Login successful now please send a command\r\n")
    should_send(via_command("Reboot"))
    responds("Reboot|1\r\n")
    reboot.get.should eq(true)
  end

  it "reports a negative reboot acknowledgement" do
    reboot = exec(:reboot)
    should_send(via_command("Reboot"))
    responds("Reboot|0\r\n")

    expect_raises(PlaceOS::Driver::RemoteException, /reboot was not acknowledged/) { reboot.get }
  end

  it "uses changed credentials and reports login and device-info errors" do
    settings({username: "operator&av", password: "p<ss"})

    info = exec(:device_info)
    should_send(via_command("Login", "operator&amp;av", "p&lt;ss"))
    responds("<P><UN>operator&amp;av</UN><Pw")
    responds("d>p&lt;")
    responds("ss</Pwd><Cmd>Login</Cmd></P>\r\nError13\r\n")
    expect_raises(PlaceOS::Driver::RemoteException, /Login failed: Error13/) { info.get }

    info = exec(:device_info)
    should_send(via_command("Login", "operator&amp;av", "p&lt;ss"))
    responds("Login successful now please send a command\r\n")
    should_send(via_command("GetSerialNo", "operator&amp;av"))
    responds("Error701\r\n")
    expect_raises(PlaceOS::Driver::RemoteException, /GetSerialNo failed: Error701/) { info.get }
  end

  it "runs the configured reboot cron in its configured timezone" do
    timezone = "Pacific/Auckland"
    start = Time.local(Time::Location.load(timezone)) + 3.seconds
    cron = "#{start.second} #{start.minute} #{start.hour} * * *"
    defaults = {username: "su", password: "supass"}
    settings(defaults.merge({reboot_cron: cron, reboot_timezone: timezone}))

    should_send(via_command("Login", password: "supass"), 9.seconds)
    responds("Login successful now please send a command\r\n")
    should_send(via_command("Reboot"))
    responds("Reboot|1\r\n")
  ensure
    settings({username: "su", password: "supass"})
  end
end

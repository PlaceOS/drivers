require "placeos-driver"
require "./models"

# docs: https://vergesense.readme.io/reference/reference-getting-started

class Vergesense::VergesenseAPI < PlaceOS::Driver
  # Discovery Information
  descriptive_name "Vergesense API"
  generic_name :Vergesense
  uri_base "https://api.vergesense.com"
  description "for more information visit: https://vergesense.readme.io/"

  default_settings({
    vergesense_api_key: "VS-API-KEY",
  })

  @api_key : String = ""

  getter buildings : Array(Building) = [] of Building
  getter floors : Hash(String, Floor) = {} of String => Floor
  getter spaces : Hash(String, String) = {} of String => String

  @debug_payload : Bool = false
  @poll_every : Time::Span? = nil
  @sync_lock : Mutex = Mutex.new

  def on_load
    on_update
    schedule.in(200.milliseconds) { init_sync }
  end

  def on_update
    @api_key = setting(String, :vergesense_api_key)
    @debug_payload = setting?(Bool, :debug_payload) || false

    @poll_every = setting?(Int32, :poll_every).try &.seconds

    schedule.clear
    if poll_time = @poll_every
      schedule.every(poll_time) { init_sync }
    end
  end

  # Performs initial sync by loading buildings / floors / spaces
  def init_sync
    @sync_lock.synchronize do
      init_buildings
      floors = fetch_floors
      sensor_statuses = fetch_hardware_statuses
      spaces = Array(Space).from_json(get_request("/spaces"))

      @floors.merge!(floors)
      spaces.each { |space| update_floor_space(space, sensor_statuses) }
      init_floors_status

      self["init_complete"] = true
    rescue error
      logger.error(exception: error) { "failed to perform vergesense API sync" }
      clear_sensor_statuses
    end
  end

  EMPTY_HEADERS    = {} of String => String
  SUCCESS_RESPONSE = {HTTP::Status::OK, EMPTY_HEADERS, nil}

  # Webhook endpoint for space_report API, expects version 2
  def space_report_api(method : String, headers : Hash(String, Array(String)), body : String)
    logger.debug { "space_report API received: #{method},\nheaders #{headers},\nbody size #{body.size}" }
    logger.debug { body } if @debug_payload

    # Parse the data posted
    begin
      remote_space = Space.from_json(body)
      logger.debug { "parsed vergesense payload" }

      update_floor_space(remote_space)
      update_single_floor_status(remote_space.floor_key, @floors[remote_space.floor_key]?)
    rescue e
      logger.error { "failed to parse vergesense space_report API payload\n#{e.inspect_with_backtrace}" }
      logger.debug { "failed payload body was\n#{body}" }
    end

    # Return a 200 response
    SUCCESS_RESPONSE
  end

  def floor_key(space_id : String)
    @spaces[space_id]
  end

  private def init_buildings
    @buildings = Array(Building).from_json(get_request("/buildings"))
  end

  private def fetch_floors : Hash(String, Floor)
    floors = {} of String => Floor
    @buildings.each do |building|
      building_with_floors = BuildingWithFloors.from_json(get_request("/buildings/#{building.building_ref_id}"))
      building_with_floors.floors.each do |floor|
        floor_key = "#{building.building_ref_id}-#{floor.floor_ref_id}".strip
        floors[floor_key] = floor
      end
    end
    floors
  end

  private def clear_sensor_statuses
    @floors.each do |floor_key, floor|
      next unless floor.spaces.any?(&.sensor_status)
      floor.spaces.each { |space| space.sensor_status = nil }
      update_single_floor_status(floor_key, floor)
    end
  end

  private def init_floors_status
    @floors.each do |floor_key, floor|
      update_single_floor_status(floor_key, floor)
    end
  end

  private def update_single_floor_status(floor_key, floor)
    if floor_key && floor
      self[floor_key] = floor.not_nil!
    end
  end

  # Finds a space on a given floor and updates it in place.
  private def update_floor_space(remote_space, sensor_statuses : Hash(String, String)? = nil)
    floor = @floors[remote_space.floor_key]?
    if floor
      floor_space = floor.spaces.find { |space| space.ref_id == remote_space.ref_id }
      remote_space.timestamp ||= remote_space.last_report_time?
      # Webhooks carry occupancy updates, while only polls refresh hardware health.
      remote_space.sensor_status = if sensor_statuses
                                     space_sensor_status(remote_space, sensor_statuses)
                                   else
                                     floor_space.try &.sensor_status
                                   end
      if floor_space
        floor_space.building_ref_id = remote_space.building_ref_id
        floor_space.floor_ref_id = remote_space.floor_ref_id
        floor_space.people = remote_space.people
        floor_space.motion_detected = remote_space.motion_detected
        floor_space.timestamp = remote_space.timestamp
        floor_space.environment = remote_space.environment
        floor_space.name = remote_space.name if remote_space.name
        floor_space.capacity = remote_space.capacity if remote_space.capacity
        floor_space.max_capacity = remote_space.max_capacity if remote_space.max_capacity
        floor_space.signs_of_life = remote_space.signs_of_life?
        floor_space.sensor_status = remote_space.sensor_status
      else
        remote_space.signs_of_life = remote_space.signs_of_life?
        floor.spaces << remote_space
      end

      # cache the lookups for simple floor discovery
      if space_ref = remote_space.ref_id
        @spaces[space_ref] = remote_space.floor_key
      end
    end
  end

  # /spaces combines counts from all reporting sensors. A common status is
  # meaningful only when each report maps to hardware with that status.
  private def space_sensor_status(space, sensor_statuses) : String?
    reports = space.last_reports
    return unless reports

    status = nil
    reports.each do |report|
      sensor_id = report.hardware_id
      return unless sensor_id && (network_status = sensor_statuses[sensor_id]?)
      return if status && status != network_status
      status = network_status
    end
    status
  end

  # https://vergesense.readme.io/reference/hardware_sensors
  private def fetch_hardware_statuses : Hash(String, String)
    statuses = {} of String => String
    paginated_request("/hardware/sensors") do |raw_json|
      Array(HardwareSensor).from_json(raw_json, "data").each do |sensor|
        if status = sensor.network_status
          statuses[sensor.id] = status
        end
      end
    end
    statuses
  rescue error
    # don't prevent the space sync if hardware status is unavailable
    logger.warn(exception: error) { "failed to obtain hardware sensor status" }
    {} of String => String
  end

  private def get_request(path)
    response = get(path,
      headers: {
        "vs-api-key" => @api_key,
      }
    )

    if response.success?
      response.body
    else
      raise "unexpected response #{response.status_code}\n#{response.body}"
    end
  end

  private def paginated_request(path, &)
    max_pages = 100
    loop do
      response = get(path,
        headers: {
          "vs-api-key" => @api_key,
        }
      )

      if response.success?
        body_json = response.body
        yield body_json

        max_pages -= 1
        break if max_pages <= 0

        pagination = Pagination.from_json(body_json, "links") rescue Pagination.new
        next_request = pagination.next_page
        break unless next_request
        path = next_request
      else
        raise "unexpected response #{response.status_code}\n#{response.body}"
      end
    end
  end
end

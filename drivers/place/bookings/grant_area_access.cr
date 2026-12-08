require "placeos-driver"
require "simple_retry"
require "placeos-driver/interface/mailer"
require "placeos-driver/interface/mailer_templates"
require "placeos-driver/interface/zone_access_security"
require "../booking_model"
require "../desk_source"

class Place::Bookings::GrantAreaAccess < PlaceOS::Driver
  include PlaceOS::Driver::Interface::MailerTemplates
  include Place::DeskSource

  descriptive_name "PlaceOS Booking Area Access"
  generic_name :BookingAreaAccess
  description "ensures users can access areas they have booked. i.e. a private office allocated to a user"

  default_settings({
    # the channel id we're looking for events on
    lookup_using_username:    true,
    _security_zone_whitelist: ["zone_name_or_id"],

    # transient failures (calendar, staff API, security system) are retried
    # with exponential backoff before being treated as a real failure
    _request_retries:     3,
    _request_backoff:     2,
    _request_max_backoff: 10,

    # At 10:00 on every day-of-week from Monday through Friday
    _email_cron:      "0 10 * * 1-5",
    _email_errors_to: "admin@org.com",

    # read desks from `_DESKS_` assets instead of the level `desks` metadata
    use_desk_assets: false,
  })

  accessor calendar : Calendar_1
  accessor staff_api : StaffAPI_1
  accessor locations : LocationServices_1

  def security_system
    system.implementing(Interface::ZoneAccessSecurity).first
  end

  def on_load
    monitor("staff/booking/changed") do |_subscription, payload|
      logger.debug { "received booking changed event #{payload}" }
      check_access(Booking.from_json payload)
    end

    on_update
  end

  @mutex = Mutex.new

  # user_id => Array(special access)
  getter allocations : Hash(String, Array(String)) = {} of String => Array(String)
  # user_id => Array(special access) the user had before we allocated it,
  # this access belongs to another system so we never remove it
  getter preexisting : Hash(String, Array(String)) = {} of String => Array(String)
  getter cached_username : Hash(String, String) = {} of String => String
  getter cached_user_lookups : Hash(String, String | Int64) = {} of String => String | Int64
  getter cached_zone_lookups : Hash(String, String | Int64) = {} of String => String | Int64
  getter security_zone_whitelist : Array(String | Int64) = [] of String | Int64

  @lookup_using_username : Bool = false
  @email_errors_to : String? = nil
  @notify_no_swipe_card : Set(String) = Set(String).new

  @request_retries : Int32 = 3
  @request_backoff : Time::Span = 2.seconds
  @request_max_backoff : Time::Span = 10.seconds

  # retries transient failures with exponential backoff, the error from the
  # final attempt propagates to the caller so it can be handled as a real failure
  protected def with_retry(description : String, &block : -> T) : T forall T
    SimpleRetry.try_to(
      # +1: the initial attempt plus @request_retries retries
      max_attempts: @request_retries + 1,
      base_interval: @request_backoff,
      max_interval: @request_max_backoff,
    ) do |attempt, last_error|
      logger.warn(exception: last_error) { "retrying #{description} (attempt #{attempt})" } if last_error
      block.call
    end
  end

  def notify_no_swipe_card
    @mutex.synchronize { @notify_no_swipe_card.to_a }
  end

  def on_update
    @building_id = nil
    @timezone = nil
    @systems = nil

    @lookup_using_username = setting?(Bool, :lookup_using_username) || false
    @request_retries = setting?(Int32, :request_retries) || 3
    @request_backoff = (setting?(Int32, :request_backoff) || 2).seconds
    @request_max_backoff = (setting?(Int32, :request_max_backoff) || 10).seconds
    @security_zone_whitelist = setting?(Array(String | Int64), :security_zone_whitelist) || [] of String | Int64

    # we ensure that allocations are recorded so we can unallocate as required
    @mutex.synchronize do
      @allocations = setting?(Hash(String, Array(String)), :permissions_allocated) || Hash(String, Array(String)).new
      @preexisting = setting?(Hash(String, Array(String)), :permissions_preexisting) || Hash(String, Array(String)).new
    end

    schedule.clear
    schedule.every(30.minutes) { ensure_booking_access }

    @email_errors_to = setting?(String, :email_errors_to)
    if @email_errors_to && (cron = setting?(String, :email_cron))
      schedule.cron(cron, timezone) { notify_issues }
    end
  end

  getter building_id : String do
    with_retry("building id lookup") { locations.building_id.get.as_s }
  end

  # Grabs the list of systems in the building
  getter systems : Hash(String, Array(String)) do
    with_retry("systems in building lookup") do
      staff_api.systems_in_building(building_id).get.as_h.transform_values(&.as_a.map(&.as_s))
    end
  end

  def levels : Array(String)
    systems.keys
  end

  # system or building timezone
  protected getter timezone : Time::Location do
    tz = config.control_system.try(&.timezone) || with_retry("building timezone lookup") { staff_api.zone(building_id).get["timezone"].as_s }
    Time::Location.load(tz)
  end

  protected def check_access(booking : Booking)
    now = Time.local(timezone)
    end_of_day = now.at_end_of_day

    return unless booking.booking_start <= end_of_day.to_unix && booking.booking_end >= now.to_unix
    ensure_booking_access
  end

  def username_lookup(email : String) : String
    email = email.strip.downcase
    if username = cached_username[email]?
      username
    else
      username = with_retry("username lookup for #{email}") do
        calendar.get_user(email).get["username"]?.try(&.as_s.downcase) || email
      end
      if username == email
        cached_username[email] = email
      else
        cached_username[email] = username
      end
      username
    end
  end

  def user_id?(email : String) : String | Int64 | Nil
    security = security_system
    lookup_user_id security, email.downcase
  end

  protected def lookup_user_id(security, email : String) : String | Int64 | Nil
    id = cached_user_lookups[email]?
    return id if id

    if @lookup_using_username && (username = username_lookup(email))
      json = (with_retry("card holder lookup for #{username}") { security.card_holder_id_lookup(username).get } rescue nil)
      if json && json.raw
        id = (String | Int64).from_json(json.to_json)
        cached_user_lookups[email] = id
        return id
      end
    end

    # handle the case where we have a json `null` response
    json = (with_retry("card holder lookup for #{email}") { security.card_holder_id_lookup(email).get } rescue nil)
    if json && json.raw
      cached_user_lookups[email] = (String | Int64).from_json(json.to_json)
    end
  end

  def zone_id?(name_or_id : String) : String | Int64 | Nil
    security = security_system
    lookup_zone_id security, name_or_id
  end

  protected def lookup_zone_id(security, name_or_id : String) : String | Int64 | Nil
    id = cached_zone_lookups[name_or_id]?
    return id if id

    # check if this was a name and lookup the id
    # (a failure here might just mean the name is unknown, so we fall through
    #  to checking if an id was provided before giving up)
    id_raw = with_retry("zone id lookup for #{name_or_id}") { security.zone_access_id_lookup(name_or_id).get } rescue nil
    if id_raw && (id = id_raw.as_s? || id_raw.as_i64?)
      cached_zone_lookups[name_or_id] = id
      return id
    end

    # check if the ID was passed directly
    if (with_retry("zone lookup for #{name_or_id}") { security.zone_access_lookup(name_or_id).get } rescue nil)
      cached_zone_lookups[name_or_id] = name_or_id
      return name_or_id
    end

    # otherwise the id or name is probably incorrect
    logger.warn { "Zone lookup failed for: #{name_or_id}" }
    nil
  end

  # returns desk_id => security zone names / ids
  def desks(level_id : String, blocked : Hash(String, Array(String)) = {} of String => Array(String)) : Hash(String, Array(String))
    desks = with_retry("desk lookup for #{level_id}") { level_desks(level_id) }
    security = {} of String => Array(String)

    desks.each do |desk|
      groups = desk.security.reject(&.empty?)
      next if groups.empty?

      allowed, denied = groups.partition { |group| security_zone_whitelist.empty? || security_zone_whitelist.includes?(group) }
      security[desk.id] = allowed unless allowed.empty?
      blocked[desk.id] = denied unless denied.empty?
    end
    security
  end

  protected def has_access?(security, zone_id, user_id) : Bool
    has_access = with_retry("access check of #{user_id} in zone #{zone_id}") do
      (String | Int64 | Nil).from_json(security.zone_access_member?(zone_id, user_id).get_json)
    end
    !!has_access
  end

  @check_mutex : Mutex = Mutex.new
  @performing_check : Bool = false
  @check_queued : Bool = false

  def ensure_booking_access
    errors = [] of String
    # desk id => security zones
    # where mapping blocked due to not being whitelisted
    blocked = {} of String => Array(String)

    @check_mutex.synchronize do
      if @performing_check
        @check_queued = true
        return
      end

      @performing_check = true
      @check_queued = false
    end

    @mutex.synchronize do
      @notify_no_swipe_card = Set(String).new
      now = Time.local(timezone).at_beginning_of_day
      end_of_day = 3.days.from_now.in(timezone).at_end_of_day

      access_required = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }

      # calculate who needs access
      # NOTE:: a partial view of the bookings would look like access should be
      # revoked, so any failure here has to abort the sync and try again later
      begin
        levels.each do |level_id|
          desks = desks(level_id, blocked)
          next if desks.empty?

          desk_bookings = with_retry("desk booking query for #{level_id}") do
            staff_api.query_bookings(now.to_unix, end_of_day.to_unix, zones: {level_id}, type: "desk").get.as_a
          end
          next if desk_bookings.empty?

          desk_bookings.each do |booking|
            desk = booking["asset_id"].as_s
            if security = desks[desk]?
              user_access = access_required[booking["user_email"].as_s.downcase]
              user_access.concat security
              user_access.uniq!
            end
          end
        end
      rescue error
        msg = "aborting sync, unable to obtain the list of bookings requiring access"
        errors << msg
        logger.error(exception: error) { msg }
        return
      end

      # apply access this access to the system, need to find the differences
      allocations = @allocations
      logger.debug { "found #{access_required.size} users that need access" }

      if allocations == access_required
        logger.debug { "no access changes are required" }
        return
      end

      remove = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }
      add = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }

      # Collect all keys from both hashes
      all_keys = allocations.keys.concat(access_required.keys)
      all_keys.each do |key|
        current = allocations[key]? || [] of String
        desired = access_required[key]? || [] of String

        # Calculate elements to remove and add
        to_remove = current - desired
        to_add = desired - current

        # Add to `remove` hash if there are elements to remove
        remove[key] = to_remove unless to_remove.empty?

        # Add to `add` hash if there are elements to add
        add[key] = to_add unless to_add.empty?
      end

      logger.debug { "deleting permissions: #{remove.size}" }
      logger.debug { "granting permissions: #{add.size}" }

      # apply the differences
      preexisting = @preexisting
      security = security_system
      remove.each do |user_email, zones|
        # access the user had before we allocated it is left in place,
        # we just stop tracking it
        existing = preexisting[user_email]? || [] of String
        released, zones = zones.uniq.partition { |zone| existing.includes?(zone) }
        unless released.empty?
          existing.reject! { |zone| released.includes?(zone) }
          preexisting.delete(user_email) if existing.empty?
          logger.debug { "leaving preexisting access for #{user_email} in: #{released.join(", ")}" }
        end
        next if zones.empty?

        begin
          user_id = lookup_user_id(security, user_email)
          raise "unable to find user_id for: #{user_email}" unless user_id

          zones.each do |zone|
            begin
              zone_id = lookup_zone_id(security, zone)
              raise "unable to find zone_id for: #{zone}" unless zone_id
              if has_access?(security, zone_id, user_id)
                with_retry("removal of #{user_email} from security zone #{zone}") do
                  security.zone_access_remove_member(zone_id, user_id).get
                end
              end
            rescue error
              # add the user back to the zone so it can be removed in a later sync
              access_required[user_email] << zone
              msg = "failed to remove #{user_email} from security zone: #{zone}"
              errors << msg
              logger.warn(exception: error) { msg }
            end
          end
        rescue error
          # (excluding any preexisting access that has been released)
          access_required[user_email] = allocations[user_email] - released
          @notify_no_swipe_card << user_email if add.includes?(user_email)
          add.delete(user_email)
          msg = "failed to remove #{user_email} from security zones"
          errors << msg
          logger.warn(exception: error) { msg }
        end
      end

      add.each do |user_email, zones|
        begin
          user_id = lookup_user_id(security, user_email)
          raise "unable to find user_id for: #{user_email}" unless user_id

          zones.uniq!.each do |zone|
            begin
              zone_id = lookup_zone_id(security, zone)
              raise "unable to find zone_id for: #{zone}" unless zone_id
              if has_access?(security, zone_id, user_id)
                # granted by another system, record it so we don't remove it
                existing = preexisting[user_email]? || (preexisting[user_email] = [] of String)
                existing << zone unless existing.includes?(zone)
              else
                with_retry("addition of #{user_email} to security zone #{zone}") do
                  security.zone_access_add_member(zone_id, user_id).get
                end
              end
            rescue error
              # remove the user from the recorded zone so it can be added in a later sync
              access_required[user_email].delete zone
              @notify_no_swipe_card << user_email
              msg = "failed to add #{user_email} to security zone: #{zone}"
              errors << msg
              logger.warn(exception: error) { msg }
            end
          end
        rescue error
          access_required.delete(user_email)
          @notify_no_swipe_card << user_email
          msg = "failed to add #{user_email} to security zones"
          errors << msg
          logger.warn(exception: error) { msg }
        end
      end

      # save the newly applied access permissions
      # (in-memory state is updated first so a failed save doesn't re-apply
      #  changes that have already been made against the security system)
      @allocations = access_required
      begin
        with_retry("saving the applied permissions") do
          define_setting(:permissions_allocated, access_required)
          define_setting(:permissions_preexisting, preexisting)
        end
      rescue error
        msg = "failed to save the applied permissions"
        errors << msg
        logger.error(exception: error) { msg }
      end
    ensure
      # expose errors and anything blocked as not on the whitelist
      self[:sync_errors] = errors
      self[:sync_blocked] = blocked

      @check_mutex.synchronize do
        @performing_check = false
        spawn { ensure_booking_access } if @check_queued
      end
    end
  end

  @[Security(Level::Support)]
  def security_zone_report
    # desk id => security ids
    blocked = {} of String => Array(String)
    found = {} of String => Array(String)
    levels.each do |level_id|
      found.merge! desks(level_id, blocked)
    end

    found_values = found.values.flatten.uniq!
    security_groups = (found.values + blocked.values).flatten
    in_whitelist_only = security_zone_whitelist - security_groups

    {
      blocked:           blocked,
      allocated:         found_values,
      in_whitelist_only: in_whitelist_only,
    }
  end

  @[Security(Level::Support)]
  def approve_security_zone_list
    # save all the security zones to the whitelist
    details = security_zone_report
    new_whitelist = details[:in_whitelist_only] + details[:allocated] + details[:blocked].values.flatten.uniq!
    whitelist_strings = new_whitelist.compact_map { |item| item.as(String) if item.is_a?(String) }.sort!
    whitelist_ints = new_whitelist.compact_map { |item| item.as(Int64) if item.is_a?(Int64) }.sort!

    new_whitelist = [] of String | Int64
    new_whitelist.concat whitelist_strings
    new_whitelist.concat whitelist_ints

    define_setting(:security_zone_whitelist, new_whitelist)
    new_whitelist
  end

  # =========================
  # MailerTemplates interface
  # =========================

  def template_fields : Array(TemplateFields)
    [
      TemplateFields.new(
        trigger: {"security", "area_access_errors"},
        name: "Booking Area Access Errors",
        description: "Email sent when there are errors adding users to security groups so they can access the desk they have booked or allocated",
        fields: [
          {name: "errors", description: "a formatted list of email addresses to security groups that could not be applied"},
          {name: "system_id", description: "the system with the BookingAreaAccess driver"},
        ]
      ),
      TemplateFields.new(
        trigger: {"security", "no_access_card_found"},
        name: "User with no access card",
        description: "Email sent to the user who can't be added to security groups as they probably don't have an active swipe card",
        fields: [] of NamedTuple(name: String, description: String)
      ),
    ]
  end

  def mailer
    system.implementing(Interface::Mailer)[0]
  end

  def notify_issues
    sync_blocked = status?(Hash(String, Array(String)), :sync_blocked) || Hash(String, Array(String)).new
    sync_errors = status?(Array(String), :sync_errors) || [] of String
    return if sync_blocked.empty? && sync_errors.empty?

    issue_list = String.build do |io|
      if !sync_blocked.empty?
        io << "security groups not in the whitelist: <br>\n"
        io << "===================================== <br>\n"

        sync_blocked.each do |desk_id, security_zones|
          io << "desk: #{desk_id}, security group: #{security_zones.join(", ")} <br>\n"
        end
        io << " <br><br>\n\n"
      end

      if !sync_errors.empty?
        io << "unable to allocate desks for: <br>\n"
        io << "============================= <br>\n"

        sync_errors.each do |error|
          io << " - "
          io << error
          io << " <br>\n"
        end
        io << " <br><br>\n\n"
      end
    end

    mailer.send_template(@email_errors_to.as(String), {"security", "area_access_errors"}, {
      errors:    issue_list,
      system_id: config.control_system.try(&.id),
    })

    user_emails = notify_no_swipe_card

    mailer.send_template(
      to: [] of String,
      template: {"security", "no_access_card_found"},
      args: {} of String => String,
      bcc: user_emails
    ) unless user_emails.empty?
  end
end

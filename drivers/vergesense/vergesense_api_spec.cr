require "placeos-driver/spec"

DriverSpecs.mock_driver "Vergesense::VergesenseAPI" do
  buildings_response = %([{
      "name": "HQ 1",
      "building_ref_id": "HQ1",
      "address": null
    }])

  floor_response = %({
  "building_ref_id": "HQ1",
  "capacity": 84,
  "minimum_social_distance": 2.0,
  "floors": [
    {
      "name": "Floor 1",
      "floor_ref_id": "FL1",
      "capacity": 84,
      "max_capacity": 60,
      "spaces": [
        {
          "name": "Conference Room 0721",
          "space_ref_id": "CR_0721",
          "space_type": "conference_room",
          "capacity": 4,
          "max_capacity": 3,
          "sensors": [
            {
              "id": "L_000018",
              "partitions": [
                {
                  "id": "L_000018/321"
                }
              ]
            }
          ],
          "geometry": {
            "type": "Polygon",
            "coordinates": [
              [
                [
                  93.850772,
                  44.676952
                ],
                [
                  93.850739,
                  44.676929
                ],
                [
                  93.850718,
                  44.67695
                ],
                [
                  93.850751,
                  44.676973
                ],
                [
                  93.850772,
                  44.676952
                ],
                [
                  93.850772,
                  44.676952
                ]
              ]
            ]
          }
        }
      ]
    }
  ]
})

  inventory = {"/buildings" => buildings_response, "/buildings/HQ1" => floor_response}
  inventory.each do |path, payload|
    expect_http_request do |request, response|
      request.path.should eq(path)
      response << payload
    end
  end

  expect_http_request do |request, response|
    request.path.should eq("/hardware/sensors")
    request.headers["vs-api-key"].should eq("VS-API-KEY")
    response << %({
      "data": [{"id": "OFF-LINE", "attributes": {"network": {"status": "offline"}}}],
      "links": {"next": "/hardware/sensors?page[number]=2", "prev": null}
    })
  end

  expect_http_request do |request, response|
    request.path.should eq("/hardware/sensors")
    request.query_params["page[number]"].should eq("2")
    response << %({
      "data": [{"id": "W91-IGI", "attributes": {"network": {"status": "online"}}}],
      "links": {"next": null, "prev": "/hardware/sensors?page[number]=1"}
    })
  end

  spaces_response = %([
    {
        "building_ref_id": "HQ1",
        "floor_ref_id": "FL1",
        "space_ref_id": "CR_0721",
        "name": "Conference Room 0721",
        "space_type": "conference_room",
        "last_reports": [
            {
                "id": "W91-IGI/865973",
                "person_count": 2,
                "signs_of_life": null,
                "motion_detected": null,
                "timestamp": "2019-07-29T18:42:19Z"
            }
        ],
        "people": {
            "count": 2,
            "distances": {
                "units": "meters",
                "values": [2.42]
            }
        }
    },
    {
      "building_ref_id": "HQ1",
      "floor_ref_id": "FL1",
      "space_ref_id": "CR_MIXED",
      "last_reports": [
        {"id": "W91-IGI", "timestamp": "2019-07-29T18:42:19Z"},
        {"id": "OFF-LINE", "timestamp": "2019-07-29T18:42:19Z"}
      ],
      "people": {"count": 0}
    }
])

  expect_http_request do |request, response|
    request.path.should eq("/spaces")
    response << spaces_response
  end

  floor = status["HQ1-FL1"]
  floor["spaces"][0].should eq({
    "building_ref_id" => "HQ1",
    "floor_ref_id"    => "FL1",
    "space_ref_id"    => "CR_0721",
    "space_type"      => "conference_room",
    "name"            => "Conference Room 0721",
    "capacity"        => 4,
    "max_capacity"    => 3,
    "people"          => {"count" => 2},
    "timestamp"       => "2019-07-29T18:42:19Z",
    "sensor_status"   => "online",
  })
  floor["spaces"][1]["sensor_status"]?.should be_nil

  # Testing webhook save
  webhook_space_report_event = %({
    "building_ref_id": "HQ1",
    "floor_ref_id": "FL1",
    "space_ref_id": "CR_0721",
    "sensor_ids": ["VS0-123", "VS1-321"],
    "person_count": 21,
    "signs_of_life": null,
    "motion_detected": true,
    "event_type": "space_report",
    "timestamp": "2019-08-21T21:10:25Z",
    "environment": {
      "sensor": "W91-IGI",
      "timestamp": "2019-08-21T21:00:00Z",
      "humidity": {"units": "%", "value": 50},
      "temperature": {"units": "C", "value": 22}
    },
    "people": {
      "count": 21,
      "distances": {
        "units": "meters",
        "values": [1.5]
      }
    }
  })

  exec(:space_report_api, method: "update", headers: {"test" => ["test"]}, body: webhook_space_report_event).get

  room = status["HQ1-FL1"]["spaces"][0]
  room["people"]["count"].should eq(21)
  room["sensor_status"].should eq("online")
  room["timestamp"].should eq("2019-08-21T21:10:25Z")
  room["motion_detected"].should eq(true)

  sync = exec(:init_sync)
  expect_http_request do |request, response|
    request.path.should eq("/buildings")
    response.status_code = 503
  end
  sync.get

  room = status["HQ1-FL1"]["spaces"][0]
  room["people"]["count"].should eq(21)
  room["sensor_status"]?.should be_nil

  sync = exec(:init_sync)
  inventory.each do |path, payload|
    expect_http_request do |request, response|
      request.path.should eq(path)
      response << payload
    end
  end
  expect_http_request do |request, response|
    request.path.should eq("/hardware/sensors")
    response.status_code = 503
  end
  expect_http_request do |request, response|
    request.path.should eq("/spaces")
    response << spaces_response
  end
  sync.get

  room = status["HQ1-FL1"]["spaces"][0]
  room["people"]["count"].should eq(2)
  room["sensor_status"]?.should be_nil
end
